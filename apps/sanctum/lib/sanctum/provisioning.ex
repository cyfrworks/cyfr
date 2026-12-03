# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Provisioning do
  @moduledoc """
  An athanor's half of being filled: who may hold it while it is filled,
  what it is allowed to run once it is, and what the row says went wrong.

  A person's own athanor is minted inside their admission's transaction
  (`mint_personal/2`, called by `Sanctum.Newcomer`): a person needs no
  registry, no namespace and no claim to have one, and a cap that refuses
  it refuses the admission before the person's row
  (`personal_admissible/1`), so no person is made without the athanor. It
  is filled after the admission commits, and again the first time something
  reads its bundle while it is unfilled (`start_provisioning/1`).
  Provisioning is idempotent — `provisioned_at`
  marks completion and every step tolerates being repeated — and loud: a
  failure leaves the row unprovisioned with its step and reason on the row
  (`provisioning_failure`), and the next read of the bundle or the next
  sign-in tries again (`after_sign_in/2`).

  ## What this module does, and what it does not

  Copying the seed bundle in, scanning it into rows, pulling the published
  closure, checking the shipped Aqua tree and indexing the athanor's agents
  are the Compendium's work, not identity's — `Compendium.Provisioning`
  owns them. This module owns the athanor's **claim**, the **consent
  bootstrap** the fill mints, the **readiness and failure writes** on the
  row, and the **tenancy writes** that mint a person their own athanor. It
  asks for the fill through the entry-facts port
  (`Sanctum.Consent.Entries.fill/4`), which the Compendium
  implements; nothing here names it. The port is asked with no transaction
  open, because the fill calls back down into this module for the claim
  and the consents.

  ## Entry points

  Everything that fills or heals an athanor holds the athanor's one claim
  row (`Arca.ProvisioningClaims`) while it works: an owner — the open
  activation and the attempt's own token, so a new opening never resumes
  an ended one's claim — an entry kind, a lease a keeper task renews on a tick, and a
  fence. What differs per entry point is what it does when the claim is
  held:

    * `after_sign_in/2`'s personal fill (`sign_in`): the row and the seat
      were written by the admission. The sign-in runs the fill's local
      half in its own request, under the claim and before the person's
      session exists, which mints the shipped entries' baseline
      consents without waiting on a registry; then the whole fill runs in
      the background under a claim of its own (`Compendium.Provisioning`).
      A local half that fails is recorded on the row and the sign-in goes
      on. A held claim means someone is filling already, and the sign-in
      adds nothing, even when the holder is a second sign-in answered at
      the same moment whose local half has not yet minted. No backoff.
    * `start_provisioning/1`, `ready/1` and `status/1` (`first_need`):
      readers never claim and never wait. They read the claim once and
      answer — filled, filling, failed — and ask for a fill only when
      nothing holds the claim and no fill failed within the last minute.
      Readers that ask at once coalesce on the claim.
    * `provision/3`, behind the explicit `athanor.provision`
      (`provision`): asks for an attempt and answers where the athanor
      stands once it has run. No backoff: a person who asks is never told
      to wait out a failure, and a claim another attempt holds answers
      `{:error, :provisioning_busy}` rather than queueing behind it.
    * `Compendium.Provisioning`'s `install_shipped/2` (`install_shipped`)
      and `sync_seeds/0` (`seed_sync`) take the claim through
      `under_claim/4` and `await_claim/6` here.

  The claim is taken under the open activation's own slot
  (`Arca.ControlPlane.member_slot/0`), verified live in the claim's
  transaction: a member that lost its slot takes no athanor, and the take
  answers `{:error, :not_owner}` as a claim that failed. The athanor's
  fence is the claim row's own; the slot is the member's, not a second
  per-athanor fence.

  The claim carries that slot (`claim/0`'s `:slot`) for as long as the
  attempt runs, and it is the only slot the attempt ever names: a member
  that loses its slot and wins it back holds a new generation, which no
  write of the earlier attempt can pass. Every write that speaks for the
  attempt verifies the slot and the claim's owner and fence live in its
  own transaction: the lease's renewal, readiness — the verdict `ready`
  and the athanor's `provisioned_at`, written together — a failure's
  verdict and its record on the row, the consent mint and its revision,
  and the agent index. An attempt whose member lost its slot, or whose
  claim a successor took, writes none of them and answers
  `{:error, :provisioning_busy}`; its claim, no longer renewed, runs out
  or is released, and the next attempt fills the athanor.

  An attempt settles its claim `ready` or `failed`; an install, a sync, a
  sign-in's local half that stood and an attempt that found the athanor
  filled release it.

  ## Giving the athanor back

  A claim is given back by the attempt that holds it, or — for an attempt
  killed where it stands, which runs no `after` — by its keeper, which
  monitors it. With the keeper gone too nothing releases it and the lease
  is the bound: one minute from the write that last stood for it. A claim
  whose keeper cannot be started at all (its supervisor not yet started,
  or gone in a shutdown or a restart) is given back at once, nothing runs
  under it, and its taker is answered `{:error, {:keeper_not_started,
  reason}}` rather than exited.

  Either releaser stops what the attempt started beside itself first, and
  waits for it to have stopped (`bounded_work/3`). A release is never what
  discovers that a pull is still running: an athanor handed to a successor
  while its predecessor still writes to it is the race the claim exists to
  prevent, so work that will not stop leaves the claim to its lease
  instead.
  """

  use Prima.InstanceParticipant

  require Logger

  alias Arca.ProvisioningClaims, as: Claims
  alias Sanctum.Context
  alias Sanctum.Tenancy.Athanors

  # How long a claim stands without its keeper renewing it, and how often
  # the keeper does. A claim nobody renews is takeable one lease after the
  # write that last stood for it, which is the bound on an athanor whose
  # attempt died with its keeper.
  @lease_ms 60_000
  @renew_ms 20_000

  # How long the keeper waits for work the attempt started beside itself
  # to stop. Past it the claim is NOT given back: a successor taking an
  # athanor its predecessor may still be writing to is the one outcome a
  # release must never cause, and the lease is the honest bound.
  @quiesce_ms 10_000

  # The keeper this process's attempt answers to. Process-local because
  # the attempt is: one task fills several athanors in turn, each under a
  # claim of its own, and a keeper is that claim's for the length of its
  # own `fun`.
  @keeper_key {__MODULE__, :keeper}

  # The one definition of the bounds a mint rate may hold:
  # `mint_per_hour_range/0` hands it to the roster's validator, and a
  # stored value outside it refuses every mint.
  @mint_per_hour_range 1..1_000_000

  @typedoc """
  The claim an attempt holds while it fills an athanor: the claim row as
  it was taken, and the member slot it was taken under.
  """
  @type claim :: %{
          required(:owner) => String.t(),
          required(:fence) => pos_integer(),
          required(:slot) => Arca.ControlPlane.slot() | :none,
          optional(atom()) => term()
        }

  @doc """
  Called after an admission commits, at every later sign-in, and whenever
  the person's namespace is recorded (`Sanctum.SignIn.record_namespace/3`):
  asks for the fill of their own athanor while it is unfilled, whose local
  half runs in this call (the moduledoc's entry points). Mints no athanor:
  a person's athanor is their admission's (`mint_personal/2`).
  """
  @spec after_sign_in(Prima.Instance.t(), String.t()) :: :ok
  def after_sign_in(instance, user_id) when is_binary(user_id) do
    case Athanors.get_by_owner(instance, user_id) do
      {:ok, %{status: "active"} = athanor} ->
        fill_after_sign_in(instance, athanor, person_ctx(instance, user_id, athanor.id))

      _none ->
        :ok
    end

    :ok
  end

  defp fill_after_sign_in(_instance, %{provisioned_at: %DateTime{}}, _ctx), do: :ok

  defp fill_after_sign_in(instance, athanor, ctx),
    do: request_fill(instance, athanor, ctx, "sign_in")

  @doc """
  Mint the person's own athanor inside their admission's transaction
  (`Sanctum.Newcomer`): a slug of this server's — their namespace when
  they have one and it is free, otherwise derived from their name —
  owned by the person. Writes only through Arca and makes no network
  call; its refusal rolls the admission back.

  It counts no cap: the admission asked `personal_admissible/1` before
  the person's row, or made the installation's administrator.

  `athanor_id`, when given, is the id the athanor takes: the one a
  protected device's enrollment reserved, which its challenge and
  certificate already name (`Sanctum.DeviceUnlock`).
  """
  @spec mint_personal(Prima.Instance.t(), Sanctum.Tenancy.Users.user(), String.t() | nil) ::
          {:ok, Sanctum.Tenancy.Athanors.athanor()} | {:error, term()}
  def mint_personal(%Prima.Instance{} = instance, %{id: user_id} = user, athanor_id \\ nil) do
    name = personal_name(user)
    attrs = %{name: name, owner_user_id: user_id, created_by: user_id}
    attrs = if is_binary(athanor_id), do: Map.put(attrs, :id, athanor_id), else: attrs

    with {:ok, slugs} <- Athanors.person_slugs(user[:namespace], name) do
      Athanors.create_personal(instance, attrs, slugs)
    end
  end

  @doc """
  Whether a person may be admitted with an athanor of their own, asked
  inside their admission's transaction before their row is written
  (`Sanctum.Newcomer`, `Arca.Users.mint/3`'s `verify:`), so a refused
  admission writes no row: the mint rate, then the server cap, counted
  under the census lock the transaction then holds to its end
  (`Sanctum.Tenancy.Athanors.personal_place/1`). `CYFR_MINT_PER_HOUR` bounds how fast
  people may arrive, and this is its only enforcement.

  The installation's first person, its administrator, is not asked: a
  server at capacity, or holding a mint rate it cannot use, must still be
  set up by the person who can act on it.
  """
  @spec personal_admissible(Prima.Instance.t()) :: :ok | {:error, term()}
  def personal_admissible(instance) do
    with :ok <- mint_allowed(instance), do: Athanors.personal_place(instance)
  end

  @doc """
  Whether the context's athanor has been filled.

  The cheap read every consumer of the bundle makes before it reads the
  bundle itself.
  """
  @spec provisioned?(Context.t()) :: boolean()
  def provisioned?(%Context{athanor_id: athanor_id, instance: instance})
      when is_binary(athanor_id) and athanor_id != "" do
    match?({:ok, %{provisioned_at: %DateTime{}}}, Athanors.get(instance, athanor_id))
  end

  def provisioned?(_ctx), do: false

  @doc """
  Ask for the context's athanor to be filled if nothing has yet, and
  answer at once — the first-need hook.

  Never waits: filling walks the seed overlay and may pull a dependency
  closure over the network, and no request path may hold a page open for
  that. The work is single-flighted per athanor, so a second caller
  finding it already running adds nothing.
  """
  @spec start_provisioning(Context.t()) :: :ok
  def start_provisioning(%Context{athanor_id: athanor_id} = ctx)
      when is_binary(athanor_id) and athanor_id != "" do
    case Athanors.get(ctx.instance, athanor_id) do
      {:ok, %{provisioned_at: %DateTime{}}} ->
        :ok

      {:ok, athanor} ->
        if fill_state(ctx.instance, athanor) == :unfilled,
          do: request_fill(ctx.instance, athanor, ctx, "first_need")

        :ok

      _ ->
        :ok
    end
  end

  def start_provisioning(_ctx), do: :ok

  @doc """
  Where the context's athanor stands, read once and answered at once —
  nothing is started and nothing is waited for.

    * `:ready` — filled.
    * `:filling` — an attempt holds the athanor's claim.
    * `:failed` — a fill failed within the last minute; no automatic fill
      starts until the minute is out.
    * `:unfilled` — not filled, and nothing in the way of a fill.
    * `:unavailable` — the claim could not be read, or there is no athanor.
  """
  @spec status(Context.t()) :: :ready | :filling | :failed | :unfilled | :unavailable
  def status(%Context{athanor_id: athanor_id, instance: instance})
      when is_binary(athanor_id) and athanor_id != "" do
    case Athanors.get(instance, athanor_id) do
      {:ok, %{provisioned_at: %DateTime{}}} -> :ready
      {:ok, athanor} -> fill_state(instance, athanor)
      _ -> :unavailable
    end
  end

  def status(_ctx), do: :unavailable

  # How long an automatic fill stays out of the way after one failed.
  @retry_after_failure_ms :timer.minutes(1)

  # An unfilled athanor, by its claim. A reader never takes the claim: the
  # fill it asks for does, from its own task.
  defp fill_state(instance, %{id: athanor_id} = athanor) do
    case Claims.current(actor(instance, athanor_id)) do
      {:ok, claim} ->
        cond do
          Claims.live?(instance, claim) -> :filling
          recently_failed?(instance, athanor, claim) -> :failed
          true -> :unfilled
        end

      {:error, :not_found} ->
        if recently_failed?(instance, athanor, nil), do: :failed, else: :unfilled

      {:error, _} ->
        :unavailable
    end
  end

  # A fill that failed recorded why on the row, and recording it announces
  # the row changed — which is what a console page reloads on. Without this
  # the reload's reads would start another attempt, fail the same way, and
  # announce again: a loop nobody asked for, from one failure.
  #
  # Only automatic fills back off. `athanor.provision` reaches `provision/3`
  # directly, so a person who asks is never told to wait.
  defp recently_failed?(instance, _athanor, %{outcome: "failed"} = claim),
    do: Claims.age_ms(instance, claim) < @retry_after_failure_ms

  defp recently_failed?(_instance, %{provisioning_failed_at: %DateTime{} = failed_at}, _claim),
    do: DateTime.diff(DateTime.utc_now(), failed_at, :millisecond) < @retry_after_failure_ms

  defp recently_failed?(_instance, _athanor, _claim), do: false

  @doc """
  Ask for the fill if needed, and say whether the athanor can run a turn
  yet.

  `:ok` when the athanor is filled, `{:error, :not_provisioned}` while it
  is not — with the work asked for, so an athanor first touched over the
  wire fills without a console ever opening it.

  Reads of the bundle do not use this: the tree reads through the seed
  overlay from the moment the row exists, so a roster is real straight
  away. What a fill adds is the baseline consent a turn pins, which is why
  `Aqua.Runner` is what waits.
  """
  @spec ready(Context.t()) :: :ok | {:error, :not_provisioned}
  def ready(%Context{} = ctx) do
    if provisioned?(ctx) do
      :ok
    else
      start_provisioning(ctx)
      {:error, :not_provisioned}
    end
  end

  @doc """
  Fill an athanor, behind the explicit `athanor.provision`: ask for an
  attempt now — no backoff, since a person asked — and answer where the
  athanor stands once it has run.

  `acting_ctx` is the person's context focused on the athanor (their pull
  credential); `nil` provisions as the server (anonymous pulls). The
  filler runs the attempt in this process, so this answers for the
  attempt it asked for: an attempt another caller holds is
  `{:error, :provisioning_busy}` at once, one that failed says where and
  why, and the outcome is on the row either way. A boot that installed no
  filler raises (`Sanctum.Consent.Entries.NotInstalledError`).
  """
  @spec provision(Prima.Instance.t(), Sanctum.Tenancy.Athanors.athanor(), Context.t() | nil) ::
          {:ok, Sanctum.Tenancy.Athanors.athanor()} | {:error, term()}
  def provision(_instance, %{provisioned_at: %DateTime{}} = athanor, _ctx), do: {:ok, athanor}

  # The port's fill answers :ok only for a hook's entry kinds, which start
  # in the background; the explicit verb answers where the athanor stands.
  def provision(instance, athanor, acting_ctx) do
    case Sanctum.Consent.Entries.fill(instance, athanor, acting_ctx, "provision") do
      {:ok, _athanor} = filled -> filled
      {:error, _reason} = refused -> refused
    end
  end

  # ---- the athanor's filler ---------------------------------------------------

  # A hook's fill: the Compendium answers `:ok` without waiting on a
  # registry; a sign-in's local half has run by then (`after_sign_in/2`).
  defp request_fill(instance, athanor, acting_ctx, entry_kind) do
    :ok = Sanctum.Consent.Entries.fill(instance, athanor, acting_ctx, entry_kind)
  end

  # ---- the claim -------------------------------------------------------------

  # The owner a claim is taken under: the open activation
  # (`Arca.ControlPlane.owner/0`, read at each take), and a token of the
  # attempt's own — never another opening's, and never another attempt's.
  # With no opening nothing is taken.
  defp owner(instance) do
    case Arca.ControlPlane.owner(instance) do
      {:ok, activation} -> {:ok, activation <> "/" <> Prima.UUID7.generate_id("own")}
      :none -> {:error, :not_owner}
    end
  end

  @doc """
  The actor a claim on `athanor_id` is taken under. The claim is the
  athanor's, whoever acts: the actor names the tenant and nothing else.
  """
  @spec actor(Prima.Instance.t(), String.t()) :: Prima.Actor.t()
  def actor(instance, athanor_id), do: Context.actor(seed_ctx(instance, athanor_id))

  @doc """
  Try the athanor's claim once and run `fun` holding it. A held claim is
  answered as in progress at once, never waited out.
  """
  @spec under_claim(Prima.Instance.t(), String.t(), String.t(), (claim() -> result)) ::
          result | {:error, :provisioning_busy} | {:error, term()}
        when result: term()
  def under_claim(instance, athanor_id, entry_kind, fun) when is_function(fun, 1) do
    case take_claim(instance, athanor_id, entry_kind) do
      {:ok, claim} -> held(actor(instance, athanor_id), claim, fun)
      {:error, _} = error -> error
    end
  end

  @doc """
  Take the athanor's claim once, under this member's own slot, without
  holding it: no keeper renews or releases what this takes, so its lease
  is the bound. `under_claim/4` takes the claim here and holds it.
  """
  @spec take_claim(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, claim()} | {:error, :provisioning_busy | :not_owner} | {:error, term()}
  def take_claim(instance, athanor_id, entry_kind) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         {:ok, owner} <- owner(instance) do
      case Claims.claim(actor(instance, athanor_id), owner, entry_kind, @lease_ms, slot) do
        {:ok, claim} -> {:ok, Map.put(claim, :slot, slot)}
        {:busy, _claim} -> {:error, :provisioning_busy}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Wait out an attempt in progress, within `wait_ms`, then run `fun`
  holding the athanor's claim. The boot's seed sync has no one to answer
  to, so it waits — but one held athanor must not keep the boot from the
  next, which is what the bound is for.
  """
  @spec await_claim(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          (claim() -> result)
        ) ::
          result | {:error, :provisioning_busy} | {:error, term()}
        when result: term()
  def await_claim(instance, athanor_id, entry_kind, wait_ms, poll_ms, fun)
      when is_function(fun, 1) do
    actor = actor(instance, athanor_id)

    with {:ok, claim} <- wait_for_claim(actor, entry_kind, now_ms() + wait_ms, poll_ms) do
      held(actor, claim, fun)
    end
  end

  # The slot and the owner are asked again on every round: a member that
  # loses its slot while waiting, or whose opening ended, stops waiting
  # (`{:error, :not_owner}`, the claim's refusal of an owner its slot is
  # not), and a round never names an earlier opening's owner. The round
  # that wins keeps the slot and the owner it won under.
  defp wait_for_claim(actor, entry_kind, deadline, poll_ms) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(actor.instance),
         {:ok, owner} <- owner(actor.instance) do
      case Claims.claim(actor, owner, entry_kind, @lease_ms, slot) do
        {:ok, claim} ->
          {:ok, Map.put(claim, :slot, slot)}

        {:busy, _claim} ->
          if now_ms() < deadline do
            Process.sleep(poll_ms)
            wait_for_claim(actor, entry_kind, deadline, poll_ms)
          else
            {:error, :provisioning_busy}
          end

        {:error, _} = error ->
          error
      end
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc """
  Run `fun` beside the attempt, cut at `budget_ms`, as a child of
  `supervisor` — work the athanor's claim answers for.

  An attempt's own process is what a caller holds open, so work that may
  stall — a registry pull — runs elsewhere and is cut at a budget. Such
  work is deliberately not linked to the attempt: a pull that crashes or
  is cut must take down neither the fill nor a boot's seed sync. That
  leaves it able to outlive the attempt, and a pull still writing into an
  athanor a successor already holds is the race a claim exists to prevent.

  So the claim's **keeper** starts it. The keeper knows of the work from
  the instant it exists, rather than from a message a dying attempt might
  never have sent, and it stops it and waits for it to have stopped
  before it gives the claim back. Answers `{:ok, result}`, `:timeout` past
  the budget, or `{:exit, reason}` for work that ended by itself.

  Called by a process holding no claim — no keeper was started — the work
  runs from here under the same budget. Nothing renews or releases such a
  claim either, so its lease is what bounds both.
  """
  @spec bounded_work(atom(), pos_integer(), (-> result)) ::
          {:ok, result} | :timeout | {:exit, term()}
        when result: term()
  def bounded_work(supervisor, budget_ms, fun)
      when is_atom(supervisor) and is_integer(budget_ms) and budget_ms > 0 and
             is_function(fun, 0) do
    run_bounded(Process.get(@keeper_key), supervisor, budget_ms, fun)
  end

  defp run_bounded(keeper, supervisor, budget_ms, fun) when is_pid(keeper) do
    tag = make_ref()
    keeper_ref = Process.monitor(keeper)
    send(keeper, {:start_work, self(), tag, supervisor, fun})

    receive do
      {^tag, :started, worker} ->
        Process.demonitor(keeper_ref, [:flush])
        await_work(tag, worker, budget_ms)

      {^tag, :not_started, reason} ->
        Process.demonitor(keeper_ref, [:flush])
        {:exit, reason}

      {:DOWN, ^keeper_ref, :process, ^keeper, _reason} ->
        # The keeper is gone, so this attempt no longer answers for the
        # athanor and has nothing to start work under.
        {:exit, :claim_lost}
    end
  end

  defp run_bounded(_no_keeper, supervisor, budget_ms, fun) do
    task = Task.Supervisor.async_nolink(supervisor, fun)

    case Task.yield(task, budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      {:exit, reason} -> {:exit, reason}
      nil -> :timeout
    end
  end

  # The attempt waits for its work, and past the budget cuts it and waits
  # for the cut to land: the step after this one must not run beside work
  # this one gave up on.
  defp await_work(tag, worker, budget_ms) do
    ref = Process.monitor(worker)

    receive do
      {^tag, :result, result} ->
        Process.demonitor(ref, [:flush])
        {:ok, result}

      {:DOWN, ^ref, :process, ^worker, reason} ->
        {:exit, reason}
    after
      budget_ms ->
        Process.exit(worker, :kill)
        _ = await_down(%{ref => worker}, now_ms() + @quiesce_ms)
        Process.demonitor(ref, [:flush])
        cut_result(tag)
    end
  end

  # A result that landed while the cut was in flight is still this
  # attempt's answer; anything else is the budget's verdict.
  defp cut_result(tag) do
    receive do
      {^tag, :result, result} -> {:ok, result}
    after
      0 -> :timeout
    end
  end

  # Run `fun` under a claim this process now answers for: a keeper renews
  # the lease while it runs, and whatever `fun` did not settle is released
  # when it ends — when the attempt ends, not when the process does.
  #
  # The keeper is stopped before the release, and stopping it is what
  # quiesces whatever the attempt started beside itself, so the release
  # never discovers work still running: by then there is none.
  defp held(actor, claim, fun) do
    case keep(actor, claim) do
      {:ok, keeper} -> held_by(keeper, actor, claim, fun)
      {:error, reason} -> unkept(actor, claim, reason)
    end
  end

  defp held_by(keeper, actor, claim, fun) do
    previous = Process.put(@keeper_key, keeper)

    try do
      fun.(claim)
    after
      restore_keeper(previous)

      case stop_keeper(keeper) do
        :ok ->
          Claims.release(actor, claim.owner, claim.fence)

        :timeout ->
          Logger.error(
            "[Provisioning] #{claim.athanor_id}: work this attempt started has not stopped; " <>
              "the claim is left to its lease rather than given back"
          )
      end
    end
  end

  defp restore_keeper(nil) do
    Process.delete(@keeper_key)
    :ok
  end

  defp restore_keeper(keeper) do
    Process.put(@keeper_key, keeper)
    :ok
  end

  # The keeper renews the lease on a tick, holds what the attempt started
  # beside itself, and watches the attempt: an attempt killed where it
  # stands runs no `after`, so the keeper is what stops that work and
  # releases the claim — in that order, and only in that order. A renewal
  # refused as stale means a successor holds the athanor, and one refused
  # as `:not_owner` that this member lost the slot the claim was taken
  # under: either way what this attempt started must stop writing to it,
  # and there is nothing left to keep.
  #
  # The keeper is reported to its opening's close (`Sanctum.Outstanding`)
  # by the attempt, before the attempt goes on: an attempt killed later
  # leaves the keeper's give-back where the close sees it.
  defp keep(actor, claim) do
    attempt = self()

    with {:ok, keeper} <-
           Task.Supervisor.start_child(Sanctum.ProvisioningSupervisor, fn ->
             # A timer, not a receive timeout: the renewal is due when the
             # lease says, and a message the attempt sends must not put it
             # off.
             Process.send_after(self(), :renew, @renew_ms)
             keep_loop(actor, claim, Process.monitor(attempt), [])
           end) do
      :ok = Sanctum.Outstanding.report(actor.instance, :provisioning_keeper, keeper)
      {:ok, keeper}
    end
  catch
    # A supervisor not yet started or already gone exits its caller
    # instead of answering.
    :exit, reason -> {:error, {:supervisor_down, reason}}
  end

  # A claim no keeper stands for is given back before anything runs under
  # it: nothing would renew its lease, release it if the attempt died, or
  # stop what the attempt started beside itself. The taker is answered, so
  # a request that took it on its way (a sign-in) goes on, and the next
  # attempt fills the athanor.
  defp unkept(actor, claim, reason) do
    Logger.warning(
      "[Provisioning] #{claim.athanor_id}: lease keeper not started (#{inspect(reason)}); " <>
        "the claim is given back and nothing runs under it"
    )

    _ = Claims.release(actor, claim.owner, claim.fence)
    {:error, {:keeper_not_started, reason}}
  end

  defp keep_loop(actor, claim, ref, started) do
    receive do
      :renew ->
        case Claims.renew(actor, claim.owner, claim.fence, @lease_ms, claim.slot) do
          :ok ->
            Process.send_after(self(), :renew, @renew_ms)
            keep_loop(actor, claim, ref, started)

          _stale_or_unreadable ->
            stop_started(started)
        end

      {:stop, attempt} ->
        # The attempt finished on its own feet and is waiting to release:
        # it is answered once what it started has stopped, and not before.
        answer = stop_started(started)
        send(attempt, {:stopped, self(), answer})
        :ok

      {:start_work, attempt, tag, supervisor, fun} ->
        keep_loop(actor, claim, ref, start_work(attempt, tag, supervisor, fun, started))

      {:DOWN, ^ref, :process, _attempt, _reason} ->
        case stop_started(started) do
          :ok ->
            Claims.release(actor, claim.owner, claim.fence)

          :timeout ->
            Logger.error(
              "[Provisioning] #{claim.athanor_id}: work the dead attempt started has not " <>
                "stopped; the claim is left to its lease rather than given back"
            )
        end
    end
  end

  defp start_work(attempt, tag, supervisor, fun, started) do
    case Task.Supervisor.start_child(supervisor, fn -> send(attempt, {tag, :result, fun.()}) end) do
      {:ok, worker} ->
        send(attempt, {tag, :started, worker})
        [worker | started]

      {:error, reason} ->
        send(attempt, {tag, :not_started, reason})
        started
    end
  end

  # Stop every process this attempt started beside itself, and wait for
  # each to have stopped. Work that already ended answers at once: a
  # monitor on a process that is gone reports it immediately.
  defp stop_started([]), do: :ok

  defp stop_started(workers) do
    refs =
      Map.new(workers, fn worker ->
        ref = Process.monitor(worker)
        Process.exit(worker, :kill)
        {ref, worker}
      end)

    await_down(refs, now_ms() + @quiesce_ms)
  end

  defp await_down(refs, _deadline) when map_size(refs) == 0, do: :ok

  defp await_down(refs, deadline) do
    receive do
      {:DOWN, ref, :process, _worker, _reason} when is_map_key(refs, ref) ->
        await_down(Map.delete(refs, ref), deadline)
    after
      max(deadline - now_ms(), 0) -> :timeout
    end
  end

  # The attempt's side of the same handshake. A keeper that has already
  # stopped stopped its attempt's work with it, so its absence is an
  # answer.
  defp stop_keeper(keeper) do
    ref = Process.monitor(keeper)
    send(keeper, {:stop, self()})

    receive do
      {:stopped, ^keeper, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, ^keeper, _reason} ->
        :ok
    after
      @quiesce_ms ->
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  @doc """
  Whether the athanor's claim still reads this attempt's owner and fence,
  asked before a write the claim's own settle cannot carry.
  """
  @spec holding(Prima.Instance.t(), String.t(), claim()) :: :ok | {:error, :claim_lost}
  def holding(instance, athanor_id, claim) when is_binary(athanor_id),
    do: holding_actor(actor(instance, athanor_id), claim)

  defp holding_actor(actor, claim) do
    case Claims.current(actor) do
      {:ok, %{owner: owner, fence: fence, outcome: nil}}
      when owner == claim.owner and fence == claim.fence ->
        :ok

      _ ->
        {:error, :claim_lost}
    end
  end

  @doc """
  The claim's own verdict, written only while this attempt still holds
  it under the slot it was taken under. A verdict `ready` is readiness:
  the row's `provisioned_at`, with any earlier failure forgotten, lands in
  the verdict's own transaction (`Arca.ProvisioningClaims.settle/7`), so
  the athanor is marked filled exactly when the claim says so and only by
  the attempt that still holds both. `mark_filled/2` announces it once
  this has answered `:ok`. A claim a successor took and a slot this member
  lost are both `{:error, :claim_lost}`: the athanor is no longer this
  attempt's to speak for, and nothing is written.
  """
  @spec settle(Prima.Instance.t(), String.t(), claim(), String.t(), String.t() | nil) ::
          :ok | {:error, :claim_lost} | {:error, term()}
  def settle(instance, athanor_id, claim, "ready", detail) when is_binary(athanor_id) do
    now = DateTime.utc_now()

    verdict(instance, athanor_id, claim, "ready", detail,
      provisioned_at: now,
      provisioning_failed_at: nil,
      provisioning_failure: nil,
      updated_at: now
    )
  end

  def settle(instance, athanor_id, claim, outcome, detail) when is_binary(athanor_id),
    do: verdict(instance, athanor_id, claim, outcome, detail, [])

  # The verdict and `stamps`, the athanor row's record of it, in one write.
  defp verdict(instance, athanor_id, claim, outcome, detail, stamps) do
    case Claims.settle(
           actor(instance, athanor_id),
           claim.owner,
           claim.fence,
           outcome,
           detail,
           claim.slot,
           stamps
         ) do
      :ok -> :ok
      :stale -> {:error, :claim_lost}
      {:error, :not_owner} -> {:error, :claim_lost}
      {:error, _} = error -> error
    end
  end

  @doc """
  An attempt whose claim a successor took, or whose member lost the slot
  the claim was taken under: it marks nothing and records nothing, and the
  athanor is the next attempt's — in progress, not failed.
  """
  @spec lost(String.t()) :: {:error, :provisioning_busy}
  def lost(athanor_id) do
    Logger.warning(
      "[Provisioning] #{athanor_id}: claim lost to a later attempt, or this member's slot " <>
        "lost; nothing written"
    )

    {:error, :provisioning_busy}
  end

  # ---- what a fill asks this module for --------------------------------------

  @doc """
  The athanor row, for a filler that holds only its id. Reading tenancy
  rows is this domain's; the Compendium never queries them.
  """
  @spec athanor(Prima.Instance.t(), String.t()) ::
          {:ok, Sanctum.Tenancy.Athanors.athanor()} | {:error, term()}
  defdelegate athanor(instance, athanor_id), to: Athanors, as: :get

  @doc """
  Every filled athanor a boot's seed sync offers new media to — active,
  and already provisioned.
  """
  @spec filled_athanors(Prima.Instance.t()) :: [Sanctum.Tenancy.Athanors.athanor()]
  def filled_athanors(instance) do
    for athanor <- Athanors.list_active(instance), not is_nil(athanor.provisioned_at), do: athanor
  end

  @doc """
  The baseline consents for everything the fill registered, minted under
  the attempt's claim. `:ok` when every vouched local source holds one;
  `{:unminted, refs}` names what did not mint and why.

  A skip for "already bootstrapped", "not vouched" (a member-authored
  or edited source) or "revoked" (a grant its person revoked) is not a
  provisioning failure: those consent through the walk. An agent whose closure the bundle does not resolve is
  re-minted by a later sync once it does.
  """
  @spec bootstrap_consents(Context.t(), claim()) ::
          {:ok, Sanctum.Consent.Bootstrap.result()}
          | {:unminted, [{String.t(), term()}]}
          | {:error, term()}
  def bootstrap_consents(%Context{} = ctx, claim) do
    with {:ok, bootstrap} <- Sanctum.Consent.Bootstrap.run(ctx, claim),
         :ok <- all_minted(bootstrap) do
      {:ok, bootstrap}
    end
  end

  @doc """
  The consents a single install answers for: its own. The walk covers
  every source in the athanor, so a skip belonging to another one is that
  source's business.
  """
  @spec bootstrap_consents_for(Context.t(), claim(), String.t()) :: :ok | {:error, term()}
  def bootstrap_consents_for(%Context{} = ctx, claim, entry_ref) do
    case bootstrap_consents(ctx, claim) do
      {:ok, _bootstrap} ->
        :ok

      {:unminted, unminted} ->
        if Enum.any?(unminted, fn {skipped_ref, _reason} ->
             same_entry?(skipped_ref, entry_ref)
           end),
           do: {:error, {:consent_not_minted, entry_ref}},
           else: :ok

      {:error, _} = error ->
        error
    end
  end

  defp all_minted(%{skipped: skipped}) do
    case Enum.reject(skipped, fn {ref, reason} ->
           reason in [:already_bootstrapped, :not_vouched, :revoked] or
             Prima.AgentRef.agent_ref?(ref)
         end) do
      [] -> :ok
      unminted -> {:unminted, unminted}
    end
  end

  defp same_entry?(a, b) do
    with {:ok, a_name} <- Prima.EntryRef.to_name_ref(a),
         {:ok, b_name} <- Prima.EntryRef.to_name_ref(b) do
      a_name == b_name
    else
      _ -> a == b
    end
  end

  @doc """
  Tell the athanor's subscribers it is filled, once `settle/5`'s verdict
  `ready` has committed readiness: announcing a fill that did not finish
  would have every listener read the bundle again and ask for another
  attempt. Writes nothing; answers the row as it now reads.
  """
  @spec mark_filled(Prima.Instance.t(), Sanctum.Tenancy.Athanors.athanor()) ::
          {:ok, Sanctum.Tenancy.Athanors.athanor()} | {:error, term()}
  def mark_filled(instance, %{id: athanor_id} = athanor) do
    case announce(instance, athanor) do
      {:ok, %{provisioned_at: %DateTime{}}} = filled ->
        filled

      other ->
        Logger.error("[Provisioning] #{athanor_id} filled but not read back: #{inspect(other)}")
        other
    end
  end

  # The row as it reads after a verdict committed, announced on the
  # athanor's own topic — the kind every console subscriber already
  # re-reads the row on, so a page rendering "still being prepared" clears
  # itself rather than waiting for a reload.
  defp announce(instance, %{id: athanor_id} = athanor) do
    case athanor(instance, athanor_id) do
      {:ok, row} = read ->
        Sanctum.Notify.broadcast(instance, athanor_id, :athanor_changed, %{name: row.name})
        read

      {:error, _} = error ->
        Sanctum.Notify.broadcast(instance, athanor_id, :athanor_changed, %{
          name: Map.get(athanor, :name)
        })

        error
    end
  end

  @doc """
  Record where a fill stopped. The claim's verdict `failed` and the row's
  record of the failure land in one write, only while the claim and the
  slot it was taken under are still this attempt's (as `settle/5`'s): an
  attempt that lost either leaves the successor's record alone.

  The `bootstrap` step's list of sources that did not mint
  (`bootstrap_consents/2`'s `{:unminted, refs}`) is recorded and logged
  as each source and why, `"<ref>: <sentence>"` joined by `"; "`: the
  sentence always comes from `Prima.Refusal.message/1`, including its
  existing internal fallback for an unknown reason. Other bootstrap
  details and every other step are recorded as the term reads. The
  answer carries the original term either way.
  """
  @spec record_failure(
          Prima.Instance.t(),
          claim(),
          Sanctum.Tenancy.Athanors.athanor(),
          atom(),
          term()
        ) ::
          {:error, term()}
  def record_failure(instance, claim, athanor, step, detail) do
    said = failure_detail(step, detail)
    now = DateTime.utc_now()

    stamps = [
      provisioning_failed_at: now,
      provisioning_failure: Jason.encode!(%{"step" => to_string(step), "detail" => said}),
      updated_at: now
    ]

    case verdict(instance, athanor.id, claim, "failed", "#{step}: #{said}", stamps) do
      :ok ->
        Logger.warning("[Provisioning] #{athanor.id} not provisioned at #{step}: #{said}")

        :telemetry.execute([:cyfr, :sanctum, :provisioning, :failed], %{count: 1}, %{
          instance: instance,
          athanor_id: athanor.id,
          step: step
        })

        _ = announce(instance, athanor)

        {:error, {:provisioning_failed, step, detail}}

      {:error, :claim_lost} ->
        lost(athanor.id)

      {:error, reason} ->
        # The claim could not be read, so whether this attempt still holds
        # it is unknown: the row is left as it is.
        Logger.error(
          "[Provisioning] #{athanor.id} not provisioned at #{step} (#{said}), " <>
            "and the failure not recorded: #{inspect(reason)}"
        )

        {:error, {:provisioning_failed, step, detail}}
    end
  end

  # What a failure says on the row, in the claim and in the log: a person
  # reads the row (the chat's provisioning note, the athanor tool), so a
  # consent mint that skipped sources names each with the refusal's own
  # sentence rather than the term.
  defp failure_detail(:bootstrap, [_ | _] = skipped) do
    if Enum.all?(skipped, &match?({ref, _reason} when is_binary(ref), &1)),
      do: Enum.map_join(skipped, "; ", fn {ref, reason} -> "#{ref}: #{sentence(reason)}" end),
      else: inspect(skipped)
  end

  defp failure_detail(_step, detail), do: inspect(detail)

  defp sentence(reason), do: Prima.Refusal.message(reason)

  # ---- contexts --------------------------------------------------------------

  @doc """
  The person's context, focused on the athanor: their pull credential,
  their attribution on the minted consents.

  Permissions are stated explicitly per `Context.for_scheduled/2`'s
  convention — never `[:*]`, so what provisioning runs with is visible
  here and cannot silently widen. The path performs storage acts only
  (the seed scan, registration rows, registry pulls into `entries/`);
  it never executes a reagent, and the consent bootstrap mints via
  `granted_via: "bootstrap"`, not through the consent surface gates.
  `auth_method: :session`, the label of a person's browser sign-in, records
  provenance honestly — this context exists because the person signed
  in; no gate on this path requires the interactive class.
  """
  @spec person_ctx(Prima.Instance.t(), String.t(), String.t()) :: Context.t()
  def person_ctx(instance, user_id, athanor_id) do
    Context.build(
      instance: instance,
      user_id: user_id,
      athanor_id: athanor_id,
      permissions: [:storage_read, :storage_write],
      scope: :athanor,
      auth_method: :session,
      authenticated: true
    )
  end

  @doc "The server's own context inside `athanor_id` — what a fill runs as."
  @spec seed_ctx(Prima.Instance.t(), String.t()) :: Context.t()
  def seed_ctx(instance, athanor_id) do
    Sanctum.Context.internal(instance, user_id: "_seed", athanor_id: athanor_id, scope: :athanor)
  end

  # ---- the person's own athanor ----------------------------------------------

  # What the athanor is called: the person's screen name, else the
  # address's local part, else the namespace, else a plain word.
  defp personal_name(user) do
    cond do
      is_binary(user[:display_name]) and String.trim(user[:display_name]) != "" ->
        String.trim(user[:display_name])

      is_binary(user[:email]) and String.contains?(user[:email], "@") ->
        user[:email] |> String.split("@") |> hd()

      is_binary(user[:namespace]) ->
        user[:namespace]

      true ->
        "Me"
    end
  end

  @doc """
  The bounds a mint rate (`CYFR_MINT_PER_HOUR`, the `mint_per_hour`
  setting) may hold: the roster refuses a value outside them, so 0 is
  never read as off, and a stored value outside them refuses every mint.
  """
  @spec mint_per_hour_range() :: Range.t()
  def mint_per_hour_range, do: @mint_per_hour_range

  # The mint rate is a security bound on the personal athanors minted in
  # the last hour, not a capacity cap: unset is no bound and counts
  # nothing. Anything else that is not a bound refuses, never admits: a
  # store that cannot answer (a stale value included, which the setting
  # refuses), a count that fails, and a stored value outside the roster's
  # range (a row written past the roster, a 0 among them), since an
  # invalid bound read as no bound would open the door.
  defp mint_allowed(instance) do
    case Arca.PlatformSettings.effective(instance, "mint_per_hour") do
      {:ok, nil} ->
        :ok

      {:ok, bound} when is_integer(bound) and bound in @mint_per_hour_range ->
        mints_below(instance, bound)

      {:ok, invalid} ->
        Logger.warning(
          "[Provisioning] mint_per_hour holds #{inspect(invalid)}, outside " <>
            "#{inspect(@mint_per_hour_range)}; refusing mints until it is corrected"
        )

        mint_unverifiable()

      {:error, :unavailable} ->
        Logger.warning(
          "[Provisioning] mint_per_hour could not be read; refusing mints until it answers"
        )

        mint_unverifiable()

      {:error, reason} when reason in [:uninstalled, :unknown_key] ->
        raise "[Provisioning] mint_per_hour cannot be read: the setting is #{reason}"
    end
  end

  defp mints_below(instance, bound) do
    case Athanors.count_created_since(instance, DateTime.add(DateTime.utc_now(), -3600)) do
      {:ok, minted} when minted < bound ->
        :ok

      {:ok, _minted} ->
        {:error, {:limit_reached, :mint_per_hour, bound}}

      {:error, reason} ->
        Logger.warning(
          "[Provisioning] mint_per_hour count failed: #{inspect(reason)}; " <>
            "refusing mints until it answers"
        )

        mint_unverifiable()
    end
  end

  # The term the caps answer when they cannot decide, which the door and
  # `Prima.Refusal` already read as unavailable.
  defp mint_unverifiable, do: {:error, {:cap_unverifiable, :mint_per_hour}}
end
