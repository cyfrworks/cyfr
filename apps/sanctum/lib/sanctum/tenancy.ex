# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Tenancy do
  @moduledoc """
  Tenant resolution from the person's row.

  `resolve_status/2` is the single chokepoint the one establish recipe
  (`Sanctum.Caller`) flows through to attach the caller's athanor and
  capabilities to their Context. The athanor is the person's own, the one
  whose owner they are; the mark on their row (`users.platform_admin_at`)
  makes them the platform admin (`platform_admin: true`), which is a
  capability the context carries, never a wider scope — every request
  works inside one athanor, the person's own.

  There is no deployment "mode". A fresh install with no auth configured never
  reaches here (requests run as the unauthenticated public context). With
  auth configured, who may sign in is decided at the door
  (`Sanctum.Door`), and the rows this module reads are written by the
  person's admission (`Sanctum.Newcomer`).

  ## Test overrides

  Tests can bypass the resolution by setting
  `config :sanctum, :tenancy_resolver_override, MyResolver` — the override's
  `resolve/1` runs instead. This is honored only when the compile-time flag
  `config :prima, :test_seams_permitted, true` is set (the test
  configurations alone); every other build compiles it out entirely, so the
  override can never run.
  """

  require Logger
  alias Sanctum.Context
  alias Sanctum.Tenancy.{Athanors, Users}

  @doc """
  Merge the caller's athanor and capabilities into the context.

  Without `force: true`, no-ops when the context already carries an
  `athanor_id` (the stored value was resolved at session-create time and
  re-querying every request is wasteful). The sign-in paths, which mint a
  session for a Context that has just been admitted, pass `force: true`.

  The working athanor is the person's own, while it is active; a person
  whose athanor is archived, or who has none, has no working athanor,
  operator or not.

  A read that FAILED is `{:error, :unavailable}`, distinct from
  a person who genuinely has no athanor (`{:ok, ctx}` with no
  athanor, which the tenant gate refuses): a database blip must never read
  as "you belong nowhere, contact your administrator" — a permanent-
  sounding answer to a transient fault no operator can see.

  The reads that choose the athanor also bind the context
  (`t:Sanctum.Context.credential_binding/0`). A context that holds no
  credential yet — an admitted sign-in, the only caller that passes
  `force: true` — is stamped `source_kind: :identity` with the person's
  and the chosen athanor's generations, read after the door's verdict,
  and no source; a session or key context
  keeps its source and person generation and takes the new athanor's. One
  of the server's own principals (`synthetic_principal?/1`) has no `users`
  row, carries no binding, and can be issued nothing; any other id with
  no row names nobody, and is `{:error, :not_standing}`.
  """
  @spec resolve_status(Context.t(), keyword()) ::
          {:ok, Context.t()} | {:error, :not_standing | :unavailable}
  def resolve_status(ctx, opts \\ [])

  def resolve_status(%Context{athanor_id: athanor_id} = ctx, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    if Keyword.get(opts, :force, false), do: do_resolve(ctx), else: {:ok, ctx}
  end

  def resolve_status(%Context{} = ctx, _opts), do: do_resolve(ctx)

  # The resolution override is a test-only seam. `do_resolve/1` is
  # defined in two compile-time variants: a production release — compiled with
  # prod config, where the flag is false — gets the plain path with
  # NO override code at all, so the override can never bypass the
  # resolution regardless of how the app env is set at runtime.
  if Application.compile_env(:prima, :test_seams_permitted, false) do
    defp do_resolve(%Context{} = ctx) do
      case Application.get_env(:sanctum, :tenancy_resolver_override) do
        nil ->
          resolve_from_person(ctx)

        module ->
          case module.resolve(ctx.user_id) do
            %{athanor_id: athanor_id} ->
              {:ok, %{ctx | athanor_id: athanor_id, scope: :athanor}}

            :no_athanor ->
              {:ok, ctx}

            {:error, reason} ->
              Logger.error(
                "[Sanctum.Tenancy] resolve override failed for #{ctx.user_id}: #{inspect(reason)}"
              )

              {:error, :unavailable}
          end
      end
    end
  else
    defp do_resolve(%Context{} = ctx), do: resolve_from_person(ctx)
  end

  defp resolve_from_person(%Context{user_id: user_id} = ctx) do
    case user_row(ctx.instance, user_id) do
      {:ok, user} ->
        {ctx, athanor} = apply_person(ctx, user)
        {:ok, bind(ctx, user, athanor)}

      {:error, :not_standing} ->
        {:error, :not_standing}

      {:error, reason} ->
        Logger.error("[Sanctum.Tenancy] resolve failed for #{user_id}: #{inspect(reason)}")
        {:error, :unavailable}
    end
  end

  # The person's row. One of the server's own principals has none, and
  # resolves with no binding; any other id with no row names nobody, and
  # stands on nothing.
  defp user_row(instance, user_id) do
    case Users.get(instance, user_id) do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        if synthetic_principal?(user_id), do: {:ok, nil}, else: {:error, :not_standing}

      {:error, _} = err ->
        err
    end
  end

  # Set capability and athanor from the person's row, already read;
  # answers the context and the chosen athanor's row.
  defp apply_person(%Context{} = ctx, user) do
    athanor = working_athanor(ctx)

    {%{
       ctx
       | scope: :athanor,
         platform_admin: platform_admin?(ctx.instance, user),
         athanor_id: athanor && athanor.id
     }, athanor}
  end

  # The binding the resolve's own reads support. A context with no source
  # of its own — an admitted sign-in — is bound as `:identity`; a session
  # or key context keeps its source and its person generation and follows
  # the athanor this resolve chose.
  defp bind(%Context{} = ctx, nil, _athanor), do: %{ctx | credential_binding: nil}

  defp bind(%Context{credential_binding: %{source_kind: kind} = binding} = ctx, _user, athanor)
       when kind in [:session, :api_key] do
    %{
      ctx
      | credential_binding: %{
          binding
          | athanor_generation: athanor && athanor.security_generation
        }
    }
  end

  defp bind(%Context{} = ctx, user, athanor) do
    %{
      ctx
      | credential_binding: %{
          source_kind: :identity,
          source_id: nil,
          user_generation: user.security_generation,
          athanor_generation: athanor && athanor.security_generation
        }
    }
  end

  @typedoc """
  The generations a person and an athanor stand at, read from their rows:
  what an issuance from a context with no binding of its own is checked
  against (`Sanctum.Session.create/2`'s `:generation_snapshot`).
  """
  @type snapshot :: %{
          user_id: String.t(),
          user_generation: pos_integer(),
          athanor_id: String.t() | nil,
          athanor_generation: pos_integer() | nil
        }

  @doc """
  Read the generations `user_id` and `athanor_id` stand at now:
  `{:ok, snapshot}`, `{:error, :not_found}` when either row is absent, or
  `{:error, :unavailable}` when the store cannot answer. A snapshot is
  only a claim — the issuance that consumes it locks and rereads both
  rows and refuses a generation that has since moved.
  """
  @spec generation_snapshot(Prima.Instance.t(), String.t(), String.t() | nil) ::
          {:ok, snapshot()} | {:error, :not_found | :unavailable}
  def generation_snapshot(instance, user_id, athanor_id) when is_binary(user_id) do
    with {:ok, user} <- snapshot_row(Users.get(instance, user_id)),
         {:ok, athanor_generation} <- athanor_generation(instance, athanor_id) do
      {:ok,
       %{
         user_id: user.id,
         user_generation: user.security_generation,
         athanor_id: athanor_id,
         athanor_generation: athanor_generation
       }}
    end
  end

  defp athanor_generation(_instance, nil), do: {:ok, nil}

  defp athanor_generation(instance, athanor_id) when is_binary(athanor_id) do
    with {:ok, athanor} <- snapshot_row(Athanors.get(instance, athanor_id)),
         do: {:ok, athanor.security_generation}
  end

  defp snapshot_row({:ok, row}), do: {:ok, row}
  defp snapshot_row({:error, :not_found}), do: {:error, :not_found}
  defp snapshot_row({:error, _reason}), do: {:error, :unavailable}

  # The person's own athanor, by its owner, while it is active; otherwise
  # none. The capability keeps no athanor. An unanswerable read is none:
  # entering an athanor still reads its owner strictly.
  defp working_athanor(%Context{user_id: user_id} = ctx) when is_binary(user_id) do
    case Athanors.get_by_owner(ctx.instance, user_id) do
      {:ok, %{status: "active"} = athanor} -> athanor
      _archived_absent_or_unreadable -> nil
    end
  end

  defp working_athanor(%Context{}), do: nil

  @doc """
  Re-validate a *restored* session context against the user's CURRENT
  standing, returning the corrected context.

  Sessions persist their athanor so the per-request hot path doesn't
  re-resolve, but a change after the session was created MUST take effect
  immediately: a person the door no longer admits (`Sanctum.Door.admit_person/2`),
  removed or blocked, or an id with no `users` row that is none of
  the server's own principals (`synthetic_principal?/1`), is dropped to
  unauthenticated, a cleared
  platform administrator's mark loses the capability, and a session pointing at an
  athanor that is not the user's own active one is moved to their own —
  a platform admin included, whose capability keeps no athanor. A user
  whose own athanor is archived, or who has none, is dropped to an
  athanor-less context (the tenant gate then rejects tenant-scoped
  routes).

  A context an API key stands behind (`Sanctum.Context.key_bound?/1`)
  keeps the athanor the key was minted in, as `Sanctum.Context.focus/2`
  does. Its creator's denial drops it like any other; an athanor since
  archived or removed leaves it athanor-less.

  Cost: one `users` read, the door's one query and one `athanors` read by
  owner per restored request (each indexed). It trades those for immediate revocation instead
  of waiting out the session TTL.

  A store that cannot answer is `{:error, :unavailable}`, never the
  context as it was: every caller is a credential path, and a context kept
  unchanged would outlive a denial or a removal the store could not
  report. The caller answers 503 and the client's own retry asks again.
  """
  @spec revalidate(Context.t()) :: {:ok, Context.t()} | {:error, :unavailable}
  def revalidate(%Context{user_id: user_id} = ctx) when is_binary(user_id) do
    with {:ok, user} <- user_row(ctx.instance, user_id),
         :ok <- here(ctx.instance, user) do
      if Context.key_bound?(ctx), do: revalidate_key(ctx), else: revalidate_person(ctx, user)
    else
      {:error, :not_standing} ->
        {:ok, %{ctx | authenticated: false, athanor_id: nil, platform_admin: false}}

      {:error, reason} ->
        unavailable("user", user_id, reason)
    end
  end

  def revalidate(%Context{} = ctx), do: {:ok, ctx}

  # A person is in this CYFR while they stand and the door admits them
  # (`Sanctum.Door.admit_person/2`), the one question a sign-in asks: one
  # it no longer admits, removed or blocked, is dropped as an id with no
  # row is. One of the server's own principals has no row and is asked
  # nothing.
  defp here(_instance, nil), do: :ok

  defp here(instance, user) do
    case Sanctum.Door.admit_person(instance, user) do
      {:ok, :allowed} -> :ok
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _refused} -> {:error, :not_standing}
    end
  end

  defp revalidate_person(%Context{} = ctx, user),
    do: {:ok, ctx |> apply_person(user) |> elem(0)}

  defp revalidate_key(%Context{athanor_id: id} = ctx) when is_binary(id) and id != "" do
    case Athanors.get(ctx.instance, id) do
      {:ok, %{id: ^id, status: "active"}} -> {:ok, ctx}
      {:ok, %{id: ^id}} -> {:ok, keyless_athanor(ctx)}
      {:error, :not_found} -> {:ok, keyless_athanor(ctx)}
      {:error, reason} -> unavailable("athanor", ctx.user_id, reason)
    end
  end

  defp revalidate_key(%Context{} = ctx), do: {:ok, ctx}

  # A key acts in the one athanor it was minted in: once that athanor is
  # archived or gone, the key's context holds none, and narrows onto no
  # other.
  defp keyless_athanor(%Context{} = ctx), do: %{ctx | athanor_id: nil}

  @doc """
  The context a recovered turn continues under: the person-shaped
  context the sender's sign-in would carry (`auth_method: :session`, the
  person's full permission vocabulary), rebuilt from the turn's rows when
  the sender's own context is gone, and carrying `origin`, the origin
  stored with the work it continues (`Prima.Origin`'s wire spelling, as
  the row keeps it). The origin is the stored one and never
  one inferred from the person continuing: a programmatic turn a person
  approved continues as `programmatic`. `via` is the door its calls come
  in by (`Prima.Via`), which its caller names from the stored origin.

  Unlike `revalidate/1`, it refuses instead of degrading: `:no_origin`
  when `origin` is missing or names no origin, before anything is read;
  `:denied` when the person is not in this CYFR, removed or blocked or
  with no `users` row (the door's one question,
  `Sanctum.Door.admit_person/2`, asked first),
  `:not_member` when the turn's own athanor is not the person's,
  `:archived` when the athanor is not active, `:unavailable` when the
  store cannot answer.
  """
  @spec continuation(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          Prima.Via.t()
        ) ::
          {:ok, Context.t()}
          | {:error, :no_origin | :denied | :not_member | :archived | :unavailable}
  def continuation(instance, user_id, athanor_id, origin, via)
      when is_binary(user_id) and user_id != "" and is_binary(athanor_id) and athanor_id != "" do
    via = Context.via!(via)

    with {:ok, origin} <- stored_origin(origin) do
      case Sanctum.Door.admit_person(instance, %{id: user_id}) do
        {:ok, :allowed} ->
          case Athanors.get(instance, athanor_id) do
            {:ok, %{owner_user_id: ^user_id, status: "active"}} ->
              {:ok, continuation_context(instance, user_id, athanor_id, origin, via)}

            {:ok, %{owner_user_id: ^user_id}} ->
              {:error, :archived}

            {:ok, _another} ->
              {:error, :not_member}

            {:error, :not_found} ->
              {:error, :not_member}

            {:error, _reason} ->
              {:error, :unavailable}
          end

        {:error, :unavailable} ->
          Logger.warning(
            "[Sanctum.Tenancy] the door could not be read while continuing a turn for " <>
              "user=#{user_id} — refusing"
          )

          {:error, :unavailable}

        {:error, _refused} ->
          {:error, :denied}
      end
    end
  end

  # The origin a row stores, as the atom a context carries. Anything else
  # — no origin, or a value outside the enum — is refused, never read as
  # `interactive`.
  defp stored_origin(origin) when is_binary(origin) do
    case Prima.Origin.from_wire(origin) do
      {:ok, origin} -> {:ok, origin}
      {:error, _unknown} -> {:error, :no_origin}
    end
  end

  defp stored_origin(_origin), do: {:error, :no_origin}

  # The one site that builds a person's continuation context.
  defp continuation_context(instance, user_id, athanor_id, origin, via) do
    Context.build(
      instance: instance,
      user_id: user_id,
      athanor_id: athanor_id,
      permissions: Sanctum.Atoms.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      origin: origin,
      via: via,
      authenticated: true
    )
  end

  defp unavailable(what, user_id, reason) do
    Logger.warning(
      "[Sanctum.Tenancy] #{what} read failed during revalidation for user=#{user_id}: " <>
        "#{inspect(reason)} — refusing"
    )

    {:error, :unavailable}
  end

  @doc """
  Whether a standing channel (a webhook, an API key, a tincture token) may
  still act: its athanor is active and its creator is in this CYFR (the
  door's one question, `Sanctum.Door.admit_person/2`).

  Channels are athanor-owned. A creator is a person with a `users` row,
  or one of the server's own principals (`synthetic_principal?/1`:
  `system`, `_seed`, `webhook:<slug>`), which are never denied. The
  channels of a person removed or blocked stop, and go on from the moment
  an invitation brings them back. Any other creator — an id with no row, or none
  at all — names nobody, and its channel is refused: rows are never
  deleted, and every shipped path records a person or one of those
  principals.

  Every caller is a credential path — a webhook, an API key, a tincture
  token, a schedule about to fire — so a store that cannot answer FAILS
  CLOSED: the firing is refused and the sender's own retry asks again.
  """
  @spec channel_active?(Prima.Instance.t(), String.t() | nil, String.t() | nil) :: boolean()
  def channel_active?(instance, athanor_id, created_by) do
    athanor_active?(instance, athanor_id) and creator_here?(instance, created_by)
  end

  defp athanor_active?(instance, athanor_id) when is_binary(athanor_id) and athanor_id != "" do
    case Athanors.get(instance, athanor_id) do
      {:ok, %{status: status}} ->
        status == "active"

      {:error, :not_found} ->
        false

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.Tenancy] athanor read failed during channel re-check for " <>
            "athanor=#{athanor_id}: #{inspect(reason)} — refusing this firing"
        )

        false
    end
  end

  defp athanor_active?(_instance, _), do: false

  defp creator_here?(instance, user_id) when is_binary(user_id) do
    if synthetic_principal?(user_id) do
      true
    else
      case Sanctum.Door.admit_person(instance, %{id: user_id}) do
        {:ok, :allowed} ->
          true

        {:error, :unavailable} ->
          Logger.warning(
            "[Sanctum.Tenancy] the door could not be read during channel re-check for " <>
              "user=#{user_id} — refusing this firing"
          )

          false

        {:error, _refused} ->
          false
      end
    end
  end

  defp creator_here?(_instance, _), do: false

  # The server's own principals, declared once: `system` (the default of
  # `Sanctum.Context.internal/2`), `_seed` (`Sanctum.Provisioning.seed_ctx/2`)
  # and `webhook:<slug>` (a webhook's own context, `Sanctum.Caller`).
  @synthetic_principals ["system", "_seed"]

  @doc """
  Whether `id` is one of the server's own principals, the only creators
  and context ids that are no person and have no `users` row: `system`,
  `_seed` and `webhook:<slug>`. They are never denied. Any other id names
  a person only through a row; one with no row names nobody, and stands
  on nothing (`channel_active?/3`, `resolve_status/2`, `revalidate/1`).
  """
  @spec synthetic_principal?(term()) :: boolean()
  def synthetic_principal?(id) when is_binary(id),
    do: id in @synthetic_principals or String.starts_with?(id, "webhook:")

  def synthetic_principal?(_id), do: false

  @doc """
  Whether this person holds the operator capability: an active person
  whose row carries the platform administrator's mark
  (`users.platform_admin_at`), by id or as the row already read.

  Returns false on a failed read; capability checks fail closed.
  """
  @spec platform_admin?(Prima.Instance.t(), String.t() | map() | nil) :: boolean()
  def platform_admin?(instance, user_id) when is_binary(user_id) do
    case Users.get(instance, user_id) do
      {:ok, user} -> platform_admin?(instance, user)
      {:error, _} -> false
    end
  end

  def platform_admin?(_instance, %{status: "active", platform_admin_at: %DateTime{}}), do: true
  def platform_admin?(_instance, _user), do: false
end
