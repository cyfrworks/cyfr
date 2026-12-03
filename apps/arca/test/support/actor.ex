# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Actor do
  @moduledoc """
  The actors this suite's fixtures work as.

  Arca authorizes on the actor and nothing else, so its tests build one
  directly rather than projecting a context from the layer above. The
  three shapes here are the three the facades distinguish: a tenant's own
  caller, the server's own platform-scope caller, and a bare athanor for
  work the control plane has already narrowed to one athanor.
  """

  @athanor_id "ath_test"

  @doc """
  The CYFR every actor here acts in: the suite's open instance
  (`Arca.Test.SuiteBoot.instance/0`). `local/1` and `platform/1` take
  `instance:` for a case that acts in another.
  """
  @spec instance() :: Prima.Instance.t()
  def instance, do: Arca.Test.SuiteBoot.instance()

  @doc "The athanor `local/0` works in, and the one the suite seeds."
  @spec athanor_id() :: String.t()
  def athanor_id, do: @athanor_id

  @doc """
  A person's caller inside the well-known test athanor: athanor scope, no
  system authority, an identity to attribute a row to.
  """
  @spec local(keyword()) :: Prima.Actor.t()
  def local(opts \\ []) do
    %Prima.Actor{
      instance: Keyword.get_lazy(opts, :instance, &instance/0),
      athanor_id: Keyword.get(opts, :athanor_id, @athanor_id),
      user_id: Keyword.get(opts, :user_id, "local|local|testns"),
      authenticated: true,
      scope: :athanor,
      system: false
    }
  end

  @doc """
  The server's own caller: platform scope, so it reads across tenants, and
  system authority, so it may mutate the seed and global paths.
  """
  @spec platform(keyword()) :: Prima.Actor.t()
  def platform(opts \\ []) do
    %Prima.Actor{
      Prima.Actor.system(Keyword.get_lazy(opts, :instance, &instance/0))
      | athanor_id: Keyword.get(opts, :athanor_id),
        user_id: Keyword.get(opts, :user_id)
    }
  end

  @doc """
  The issuance options (`Arca.SecurityTransitions.Issuance`) a storage
  test writes a session or a key under: the rows named for locking, and a
  policy that admits. The policy is the identity domain's
  (`Sanctum.Issuance`); a storage test is about the write, not the
  decision.
  """
  @spec issuance(String.t()) :: keyword()
  def issuance(user_id \\ "usr_test") do
    [
      lock: %{user_id: user_id, athanor_id: nil, source: nil},
      verify: fn _rows -> :ok end
    ]
  end

  @doc """
  The grant options (`Arca.ExecutionStanding`) a storage test admits an
  execution under: the athanor's grant at the generation its row carries
  now (1 when the suite has minted no row), and a check that admits. The
  check is the identity domain's (`Sanctum.ExecutionStanding`); a storage
  test is about the write, not the decision.
  """
  @spec standing(String.t()) :: keyword()
  def standing(athanor_id \\ @athanor_id),
    do: [grant: grant(athanor_id), verify: &admits/1]

  @doc """
  The grant options a storage test writes an admitted execution under: the
  stamp its attempt stores, and a check that admits.
  """
  @spec stored() :: keyword()
  def stored, do: [grant: :stored, verify: &admits/1]

  @doc "A check that admits every grant: the storage test's stand-in for the decision."
  @spec admits(Prima.ExecutionGrant.t()) :: :ok
  def admits(%Prima.ExecutionGrant{}), do: :ok

  @doc "The grant of `athanor_id` at the generation its row carries now."
  @spec grant(String.t()) :: Prima.ExecutionGrant.t()
  def grant(athanor_id \\ @athanor_id) do
    generation =
      case Arca.ExecutionStanding.current(
             Prima.Actor.in_athanor(instance(), athanor_id),
             athanor_id
           ) do
        {:ok, %{security_generation: generation}} -> generation
        _none -> 1
      end

    {:ok, grant} = Prima.ExecutionGrant.new(athanor_id, generation)
    grant
  end

  @doc """
  The identity domain's decision over a grant, for a storage test that
  exercises it: the athanor row locked and read at the grant's generation
  (`Sanctum.ExecutionStanding.verify/1` spells the same rule).
  """
  @spec verify(Prima.ExecutionGrant.t()) :: :ok | {:error, :not_standing | :unavailable}
  def verify(%Prima.ExecutionGrant{athanor_id: athanor_id, generation: generation}) do
    case Arca.ExecutionStanding.locked(Prima.Actor.in_athanor(instance(), athanor_id), athanor_id) do
      {:ok, %{status: "active", security_generation: ^generation}} -> :ok
      {:ok, _retired} -> {:error, :not_standing}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @doc "A bare tenant caller — an athanor, and nothing else."
  @spec in_athanor(String.t()) :: Prima.Actor.t()
  def in_athanor(athanor_id), do: Prima.Actor.in_athanor(instance(), athanor_id)

  @doc """
  The `athanors` row `local/0` names, minted if the suite has not already.
  Blob storage needs no row; per-athanor settings live on it.
  """
  @spec athanor!() :: Arca.Schemas.Athanor.t()
  def athanor!(athanor_id \\ @athanor_id), do: ensure_athanor_row(athanor_id)

  # The athanor ids test fixtures name by hand, across every suite in this
  # repository. Seeded once per run, outside any sandbox, so every caller
  # that names one works against a real (active) row. The roster lives
  # here because an `athanors` row is this layer's; the identity domain's
  # own fixture seeds it through `seed_athanors!/1` below.
  @well_known [
    {"ath_test", "test"},
    {"ath_a", "ath-a"},
    {"ath_b", "ath-b"},
    {"ath_acme", "ath-acme"},
    {"ath_other", "ath-other"},
    {"ath_1", "ath-1"},
    {"ath_alpha", "ath-alpha"},
    {"ath_x", "ath-x"},
    {"ath_evt_x", "ath-evt-x"},
    {"ath_o", "ath-o"},
    {"ath_o1", "ath-o1"},
    {"ath_gamma", "ath-gamma"},
    {"ath_myorg", "ath-myorg"},
    {"ath_reg", "ath-reg"},
    {"ath_scaffold", "ath-scaffold"},
    {"ath_stub", "ath-stub"},
    {"ath_sweep", "ath-sweep"}
  ]

  @doc """
  Insert the well-known test athanor rows into `instance`'s file
  (idempotent): the suite's seed (`Arca.Test.SuiteBoot.boot!/1`'s
  `:seed`), called bound to `instance`, the suite's own CYFR, a second
  one opened beside it, or a file held by
  `Arca.Instance.Offline.with_file/3`.
  """
  @spec seed_athanors!(Prima.Instance.t()) :: :ok
  def seed_athanors!(%Prima.Instance{} = instance) do
    seed = fn ->
      for {id, slug} <- @well_known do
        ensure_athanor_row(id, name: "Test #{slug}", slug: slug, instance: instance)
      end
    end

    # On a sandbox pool, outside the sandbox: the rows must be committed
    # and visible to every test's connection, and the pool may already be
    # in manual mode when a second app's helper runs in the same BEAM. A
    # plain pool, the one `with_file/3` opens, commits each write as it
    # is. Inside the binding, `Arca.Repo` is `instance`'s pool.
    if sandbox_pool?(),
      do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Arca.Repo, seed),
      else: seed.()

    :ok
  end

  defp sandbox_pool? do
    Ecto.Adapter.lookup_meta(Arca.Repo.get_dynamic_repo()).opts[:pool] == DBConnection.Ownership
  end

  @owner_id "usr_00000000-0000-7000-8000-00000000a7e5"

  @doc """
  The person `ath_test` belongs to: the suite's signed-in person, whose
  row a test that signs in writes into its own sandbox
  (`Sanctum.TestContext.owner!/0`). No row is seeded, so a suite that
  counts people or opens the installation's setup sees none it did not
  make.
  """
  @spec owner_id() :: String.t()
  def owner_id, do: @owner_id

  # Each athanor is one person's. `ath_test` is `owner_id/0`'s; any other
  # row a test seeds is a second person's, under an owner id no other row
  # holds.
  defp owner_of("ath_test"), do: @owner_id
  defp owner_of(_athanor_id), do: Prima.UUID7.generate_id(Prima.PersonId.prefix())

  @doc """
  Insert an `athanors` row so settings-bearing paths can resolve it, in
  the file of `opts[:instance]` (the suite's CYFR by default).
  Idempotent.
  """
  @spec ensure_athanor_row(String.t(), keyword()) :: Arca.Schemas.Athanor.t()
  def ensure_athanor_row(athanor_id, opts \\ []) do
    system = Prima.Actor.system(Keyword.get_lazy(opts, :instance, &instance/0))

    case Arca.Athanors.get(system, athanor_id) do
      {:ok, athanor} ->
        athanor

      {:error, :not_found} ->
        slug =
          Keyword.get_lazy(opts, :slug, fn ->
            athanor_id
            |> String.downcase()
            |> String.replace(~r/[^a-z0-9]+/, "-")
            |> String.trim("-")
          end)

        {:ok, athanor} =
          Arca.Athanors.insert(system, %{
            id: athanor_id,
            name: Keyword.get(opts, :name, athanor_id),
            slug: slug,
            created_by: Keyword.get(opts, :created_by, "system"),
            owner_user_id: Keyword.get_lazy(opts, :owner_user_id, fn -> owner_of(athanor_id) end)
          })

        athanor
    end
  end

  @doc """
  The athanor's standing moved as its person's denial moves it — `status`
  archived, `archived_at` now and one more `security_generation` — and
  nothing else: for a test that needs an archived athanor without denying
  a person (`Arca.SecurityTransitions.deny_user/3` is the product's one
  path, and retires what the standing issued). Answers the row.
  """
  @spec archive!(String.t()) :: map()
  def archive!(athanor_id), do: standing!(athanor_id, "archived")

  @doc "The athanor reopened as its person's allow reopens it (`archive!/1`'s inverse)."
  @spec reopen!(String.t()) :: map()
  def reopen!(athanor_id), do: standing!(athanor_id, "active")

  defp standing!(athanor_id, status) do
    import Ecto.Query, only: [from: 2]

    now = DateTime.utc_now()
    archived_at = if status == "archived", do: now

    {1, _} =
      Arca.Repo.update_all(
        from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id and a.status != ^status),
        set: [status: status, archived_at: archived_at, updated_at: now],
        inc: [security_generation: 1]
      )

    {:ok, athanor} = Arca.Athanors.get(Prima.Actor.system(instance()), athanor_id)
    athanor
  end
end
