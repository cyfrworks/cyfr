# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Actor do
  @moduledoc """
  Who work runs for. An actor is the projection of a `Sanctum.Context` that
  Arca's facades and the bus accept: the CYFR it acts in (`instance`), the
  tenant (`athanor_id`), the person (`user_id`), the ingress
  request that started it (`request_id`), whether the caller authenticated
  (`authenticated`), the caller's resolved address (`client_ip`), the
  authorization plane the call is on (`plane`), whether the originating
  caller presented no credentials (`anonymous`), the tenancy scope its
  reads run under (`scope`), whether it is the server acting as itself
  (`system`) and whether the person holds the platform-admin capability
  (`platform_admin`). It attributes work and authorizes nothing: what an
  execution may do is its authority's (`Prima.Authority`).

  `instance` is the opening of the CYFR the actor acts in
  (`Prima.Instance`), and every actor names one: Arca reaches that CYFR's
  file and no other for it (`Arca.Instance.bind/3`), and refuses an actor
  whose opening has ended with `{:error, :instance_closed}`. It comes from
  the route a request arrived by, or from the opening a process started or
  claimed its work under, never from a caller's argument.

  `plane` is `:external` for every real ingress and `:guest` once the
  context has entered a WASM closure (`Sanctum.Context.enter_guest/1`); an
  actor never leaves the guest plane.

  `anonymous: true` and `athanor_id: nil` mean different things, and
  neither is a sentinel. `anonymous: true` is a guest or unauthenticated
  caller that has a tenant — a public tincture invocation runs as one.
  `athanor_id: nil` is no tenant resolved at all. A facade that takes the
  actor matches `%Prima.Actor{athanor_id: id} when is_binary(id)` and
  refuses a nil athanor before any query, so the two stay distinguishable
  in every result.

  `scope` and `system` are the two authorities Arca decides on, and they
  are two fields because they answer two questions. `scope: :platform`
  reads rows across every tenant rather than the actor's own; the record
  readers — executions, schedules, policy and MCP logs — are the callers
  that have it. `system: true` mutates the seed, global and
  tenant-reserved paths an ordinary caller may not touch. Neither implies
  the other: the server's own actor (`system/0`) holds both, and an
  internal task working inside one athanor holds `system: true` with
  `scope: :athanor` and still reads that one tenant. One field could not
  carry both without widening whichever of the two it was asked for.

  `platform_admin` is the operator capability the identity domain derived
  for the person (`Sanctum.Context`), projected so the global audit reads
  (`Arca.DecisionLog`) can require it. It widens no scope: a platform
  admin's actor still reads its own athanor everywhere else.

  On the wire (`to_wire/1`) an actor is a JCS-ready map with string keys
  carrying exactly four members: `authenticated`, always present, and
  `user_id`, `request_id` and `client_ip`, each only when it is set. The
  CYFR and the athanor are not members (the athanor is a top-level field
  of the assignment), and the plane, the anonymous flag, the scope, the
  system flag and the platform-admin capability never cross the wire:
  `from_wire/1` refuses them as unknown members. **A wire actor is not a
  live actor:** `from_wire/1` answers a `Prima.Actor.Wire`, the four
  members alone, never a `%Prima.Actor{}`, so nothing a worker hands back
  names a CYFR, reads another tenant's rows or writes a shared path, and
  no Arca facade or bus topic takes it.
  """

  alias Prima.Actor.Wire

  @enforce_keys [:instance]
  defstruct instance: nil,
            user_id: nil,
            request_id: nil,
            authenticated: false,
            client_ip: nil,
            athanor_id: nil,
            plane: :external,
            anonymous: false,
            scope: :athanor,
            system: false,
            platform_admin: false

  @type plane :: :external | :guest

  @typedoc """
  The tenancy scope an actor's reads run under: its own athanor, or every
  athanor. `:platform` is the cross-tenant read `Sanctum.Context`
  constructs only through its internal builder.

  The vocabulary is `Prima.TenancyScope`'s, where the identity domain
  reads it too.
  """
  @type scope :: Prima.TenancyScope.t()

  @type t :: %__MODULE__{
          instance: Prima.Instance.t(),
          user_id: String.t() | nil,
          request_id: String.t() | nil,
          authenticated: boolean(),
          client_ip: String.t() | nil,
          athanor_id: String.t() | nil,
          plane: plane(),
          anonymous: boolean(),
          scope: scope(),
          system: boolean(),
          platform_admin: boolean()
        }

  @optional ["user_id", "request_id", "client_ip"]
  @max_bytes 256
  @keys ["authenticated" | @optional]

  @doc """
  The server's own actor: the control plane acting as itself, for work no
  caller asked for — provisioning a seeded tree, sweeping storage,
  recovering after a restart.

  It acts in `instance` alone, carries no tenant and no person,
  `scope: :platform` so it reads across that CYFR's athanors and no other
  CYFR's, and `system: true` so it may mutate the seed, global and
  tenant-reserved paths. `authenticated: false`, because nothing
  authenticated: its authority is the `system` flag, never a credential
  someone presented.

  An internal task that works inside one athanor narrows this actor rather
  than widening a caller's:
  `%{Prima.Actor.system(instance) | athanor_id: id, scope: :athanor}` keeps
  the system authority and gives up the cross-tenant read.
  """
  @spec system(Prima.Instance.t()) :: t()
  def system(%Prima.Instance{} = instance) do
    %__MODULE__{
      instance: instance,
      athanor_id: nil,
      authenticated: false,
      scope: :platform,
      system: true
    }
  end

  @doc """
  The actor of row work inside one athanor, for a caller the control
  plane has already established by other means than a context: a
  MAC-verified host call naming its attempt, a schedule's own occurrence
  row, a recovery scan already narrowed to one athanor.

  It acts in `instance` and carries the athanor and nothing else —
  `scope: :athanor`, so it reads only that tenant, and `system: false`, so
  it may not mutate a seed, global or tenant-reserved path. The server's
  own work uses `system/1` or its documented narrowing instead, and a
  request's actor comes from the context the identity domain established.
  """
  @spec in_athanor(Prima.Instance.t(), String.t()) :: t()
  def in_athanor(%Prima.Instance{} = instance, athanor_id)
      when is_binary(athanor_id) and athanor_id != "" do
    %__MODULE__{instance: instance, athanor_id: athanor_id, scope: :athanor, system: false}
  end

  @doc """
  The four wire members of `actor` (`Prima.Actor.Wire`), what an
  assignment carries to a worker: the CYFR, the athanor and every
  authority left behind.
  """
  @spec wire(t()) :: Wire.t()
  def wire(%__MODULE__{} = actor) do
    %Wire{
      user_id: actor.user_id,
      request_id: actor.request_id,
      authenticated: actor.authenticated,
      client_ip: actor.client_ip
    }
  end

  @doc """
  The actor as its wire map: the four wire members and nothing else. A
  live actor is projected through `wire/1` first.
  """
  @spec to_wire(t() | Wire.t()) :: %{optional(String.t()) => String.t() | boolean()}
  def to_wire(%__MODULE__{} = actor), do: actor |> wire() |> to_wire()

  def to_wire(%Wire{} = wire) do
    %{"authenticated" => wire.authenticated}
    |> put_set("user_id", wire.user_id)
    |> put_set("request_id", wire.request_id)
    |> put_set("client_ip", wire.client_ip)
  end

  @doc """
  A wire actor back from its wire map: a `Prima.Actor.Wire`, never a live
  actor. Fail-closed: a member other than the four, a missing or
  non-boolean `authenticated`, or a present member that is not a string of
  1 to 256 bytes is `{:error, :invalid_actor}`. An absent `user_id`,
  `request_id` or `client_ip` is nil. `instance`, `athanor_id`, `plane`,
  `anonymous`, `scope`, `system` and `platform_admin` are not wire
  members: present, they are refused as unknown.
  """
  @spec from_wire(term()) :: {:ok, Wire.t()} | {:error, :invalid_actor}
  def from_wire(%{"authenticated" => authenticated} = wire) when is_boolean(authenticated) do
    with [] <- Map.keys(wire) -- @keys,
         true <- Enum.all?(@optional, &optional_string?(wire, &1)) do
      {:ok,
       %Wire{
         user_id: wire["user_id"],
         request_id: wire["request_id"],
         authenticated: authenticated,
         client_ip: wire["client_ip"]
       }}
    else
      _ -> {:error, :invalid_actor}
    end
  end

  def from_wire(_wire), do: {:error, :invalid_actor}

  defp put_set(map, _key, nil), do: map
  defp put_set(map, key, value), do: Map.put(map, key, value)

  defp optional_string?(wire, key) do
    case Map.fetch(wire, key) do
      :error -> true
      {:ok, value} -> is_binary(value) and byte_size(value) in 1..@max_bytes
    end
  end
end
