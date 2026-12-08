# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Cache.Keys do
  @moduledoc """
  The tenant-keyed `Arca.Cache` key shapes, in one place.

  Every key that carries an athanor (and the content-addressed WASM
  bytes) is built here — writers, readers and the invalidation in
  `Compendium.Registry` all agree on the shape because none of them spell
  it themselves. (Keys that carry no athanor —
  a legal-bodies version, a device-login ticket, an OAuth pending state —
  stay spelled at their single owner, except the identity domain's two
  per-person entries, the established-caller memo and the unreachable
  identity's pause.)

  Every athanor-keyed shape takes the `Prima.Actor` first and reads the
  tenant out of it, so a key is built from the caller the identity domain
  established and never from an argument beside the row key — the swap
  these shapes exist to prevent would otherwise read another tenant's
  cached rows. An actor with no resolved athanor raises: a key builder
  has no `{:error, _}` to answer with, and a refusal that came back as a
  term would become a cache key shared by every caller that hit it.

  One table serves every CYFR this server holds, and two CYFRs may hold
  the same athanor id, so an athanor-keyed shape is the actor's CYFR id
  around the athanor's own key, `{instance_id, {kind, athanor_id, ...}}`:
  one CYFR's cached facts never answer another's read. The kind is the
  inner key's first element, which `Arca.Cache.Sweeper` reads to spare
  what capacity eviction must not drop. `match_every/1` matches every
  row of a kind, of every athanor and CYFR, for a test's cleanup.
  """

  @doc """
  Raw WASM bytes for a digest — the fetch cache, content-addressed (a
  re-registered reference simply has a new digest) and shared across
  athanors. What makes the sharing safe is the verification on both ends
  of a hit: admission compares the served digest against the
  REQUESTING tenant's own row (`Opus.Admission`), and
  `Compendium.Registry.get_blob/2` re-hashes what it reads — a poisoned
  entry fails the requester's check, never runs under their consent.
  """
  def wasm_bytes(digest), do: {:wasm_bytes, digest}

  @doc """
  The resolved activation of an entry's static closure within an
  athanor, keyed by the root's node key and release digest.
  """
  def activation(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        node_key,
        release_digest
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:activation, athanor_id, node_key, release_digest}}

  def activation(%Prima.Actor{}, _node_key, _release_digest),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.activation/3")

  @doc "Match spec shape for every activation of one athanor."
  def match_activation(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:activation, athanor_id, :_, :_}}

  def match_activation(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.match_activation/1")

  @doc """
  The live shape digest of a source within an athanor: a versionless
  ref's for its newest release, or `{pinned_ref, release_digest}`'s for
  one installed version as its row holds it now.
  """
  def live_shape(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        source_ref
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:live_shape, athanor_id, source_ref}}

  def live_shape(%Prima.Actor{}, _source_ref),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.live_shape/2")

  @doc """
  The epoch of what one athanor's registry derives (`Arca.Cache.Epoch`):
  the registry's sweep advances it before it drops the resolved
  activations and the live shape digests, each stored under the epoch it
  was derived in and read only under that epoch
  (`Compendium.Activation`, `Sanctum.Consent.ShapeDerivation`).
  """
  def registry_epoch(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:registry_epoch, athanor_id}}

  def registry_epoch(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.registry_epoch/1")

  @doc "Match spec shape for every live shape digest of one athanor."
  def match_live_shape(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:live_shape, athanor_id, :_}}

  def match_live_shape(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.match_live_shape/1")

  @doc "An entry's row for a reference within an athanor."
  def entry_meta(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        reference
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:entry_meta, athanor_id, reference}}

  def entry_meta(%Prima.Actor{}, _reference),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.entry_meta/2")

  @doc "Match spec shape for every entry row cached for one athanor."
  def match_entry_meta(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:entry_meta, athanor_id, :_}}

  def match_entry_meta(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.match_entry_meta/1")

  @doc """
  SSE replay buffer for an execution within an athanor. The athanor is
  the actor's and the execution is the argument, so the key's tenant
  always comes from the actor and never from a string the caller
  could pass in the execution's place.
  """
  def exec_events(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        execution_id
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:exec_events, execution_id, athanor_id}}

  def exec_events(%Prima.Actor{}, _execution_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.exec_events/2")

  @doc "The external MCP tool map of an athanor."
  def external_tools(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:external_tools, athanor_id}}

  def external_tools(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.external_tools/1")

  @doc """
  The epoch an athanor's external MCP tool map is stored and read under
  (`Arca.Cache.Epoch`): a change to a server advances it.
  """
  def external_tools_epoch(%Prima.Actor{
        instance: %Prima.Instance{id: id},
        athanor_id: athanor_id
      })
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:external_tools_epoch, athanor_id}}

  def external_tools_epoch(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.external_tools_epoch/1")

  @doc "The byte total of an athanor's whole tree, for the storage cap."
  def athanor_usage(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:athanor_usage, athanor_id}}

  def athanor_usage(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.athanor_usage/1")

  # Two keys, not one {bytes, files} tuple: `bump_existing/2` is an
  # `:ets.update_counter` on the row's single value slot, so each counter
  # needs its own row to stay O(1).

  @doc "The byte total under one tenant scope of an athanor (public quota)."
  def scope_usage_bytes(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        scope
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:scope_usage, athanor_id, scope, :bytes}}

  def scope_usage_bytes(%Prima.Actor{}, _scope),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.scope_usage_bytes/2")

  @doc "The file count under one tenant scope of an athanor (public quota)."
  def scope_usage_files(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        scope
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:scope_usage, athanor_id, scope, :files}}

  def scope_usage_files(%Prima.Actor{}, _scope),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.scope_usage_files/2")

  @doc "Match spec shape for every scope-usage counter of one athanor."
  def match_scope_usage(%Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:scope_usage, athanor_id, :_, :_}}

  def match_scope_usage(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.match_scope_usage/1")

  @doc """
  The per-athanor tincture-scan de-dup lock (the console's refresh
  button). Used as mutual exclusion, so the Sweeper's protected-head list
  names it: an evicted lock would admit a duplicate scan.
  """
  def tincture_scan_running(%Prima.Actor{
        instance: %Prima.Instance{id: id},
        athanor_id: athanor_id
      })
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:tincture_scan_running, athanor_id}}

  def tincture_scan_running(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.tincture_scan_running/1")

  @doc """
  One thing known of the program in an athanor's row at one epoch: what
  its driver last read of the account (`:account`), last listed
  (`:listing`), or last read of the program's version (`:version`).
  `Opus.Brain` is the one writer. The row's next epoch is another
  program's definition, of which nothing is known.
  """
  def brain_known(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        row_id,
        epoch,
        what
      )
      when is_binary(athanor_id) and athanor_id != "" and
             what in [:account, :listing, :version, :checked],
      do: {id, {:brain_known, athanor_id, row_id, epoch, what}}

  def brain_known(%Prima.Actor{}, _row_id, _epoch, _what),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.brain_known/4")

  @doc """
  Match spec shape for everything known of the program in an athanor's
  row (`brain_known/4`), at every epoch: what a reset of its folder
  forgets.
  """
  def match_brain_known(
        %Prima.Actor{instance: %Prima.Instance{id: id}, athanor_id: athanor_id},
        row_id
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {id, {:brain_known, athanor_id, row_id, :_, :_}}

  def match_brain_known(%Prima.Actor{}, _row_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cache.Keys.match_brain_known/2")

  @doc """
  An established caller memo — `Sanctum.Caller`'s short-TTL cache of one
  finished Context, keyed by its CYFR, the session row hash and the focus
  coordinate: a hash one CYFR's file holds never finds another's memo.
  """
  def established(%Prima.Instance{id: id}, token_hash, focus_coord),
    do: {:established, id, token_hash, focus_coord}

  @doc "Match spec shape for every established memo of one session hash of `instance`."
  def match_established(%Prima.Instance{id: id}, token_hash),
    do: {:established, id, token_hash, :_}

  @doc """
  An identity whose directory this server could not reach, or which timed
  out, when it last tried to refresh the identity's head: while the entry
  lives, `Sanctum.IdentityFreshness.fresh?/2` pauses that identity's work
  without reading the directory again. Keyed by its CYFR and the person
  identifier, which names no athanor: a person's identity is no tenant's
  row, and one CYFR's failed refresh pauses nothing of another's.
  """
  def identity_unreachable(%Prima.Instance{id: id}, identifier) when is_binary(identifier),
    do: {:identity_unreachable, id, identifier}

  @doc "Match spec shape for every unreachable-identity entry of `instance`."
  def match_identity_unreachable(%Prima.Instance{id: id}), do: {:identity_unreachable, id, :_}

  @doc """
  Match spec shapes for every row of `instance`'s CYFR, whichever opening
  of it wrote the row: every key built around its id, `{id, _}` (each
  athanor-keyed shape here and the keys its owners spell that way), its
  established memos and its unreachable-identity pauses. A key naming
  verified content (`wasm_bytes/1`) names no CYFR and matches none.
  """
  @spec match_instance(Prima.Instance.t()) :: [tuple()]
  def match_instance(%Prima.Instance{id: id} = instance),
    do: [{id, :_}, match_established(instance, :_), match_identity_unreachable(instance)]

  # Each athanor-keyed kind beside its inner key's arity, kind included.
  @athanor_kinds %{
    activation: 4,
    live_shape: 3,
    registry_epoch: 2,
    entry_meta: 3,
    exec_events: 3,
    external_tools: 2,
    external_tools_epoch: 2,
    athanor_usage: 2,
    scope_usage: 4,
    tincture_scan_running: 2,
    brain_known: 5
  }

  @doc """
  Match spec shape for every row of `kind`, of every athanor and every
  CYFR: a test's way to clear what it cached, which follows the kind's
  shape here rather than spelling it.
  """
  @spec match_every(atom()) :: tuple()
  def match_every(:established), do: {:established, :_, :_, :_}

  def match_every(kind) when is_map_key(@athanor_kinds, kind),
    do: {:_, List.to_tuple([kind | List.duplicate(:_, @athanor_kinds[kind] - 1)])}
end
