# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Consent.Entries do
  @moduledoc """
  The entry facts Sanctum reads, and the filling of an athanor with its
  entries.

  Identity reads what the athanor holds in a few places: the registry row
  a ref names (a run's manifest and its dependencies, a webhook's target,
  a question's reagent, a tincture an address serves) and whether the
  release a frame runs reads as a desktop or an app under the frame's
  rules (a stream's admission), and the canvas a person's new shared
  thread starts with (its making). None of that is identity's to know, and
  all of it lives in the Compendium, so the contract is written here, in
  the domain that depends on it, and the Compendium implements it
  (`Compendium.ConsentFacts`).

  The *shapes* both sides read — a manifest's `needs` and `caps` blocks,
  an entry path, the ordering that picks a name's newest row — are data
  from `Prima.Manifest.Needs`, `Prima.Manifest.Caps`, `Prima.EntryPath`
  and `Prima.EntryRow`, not callbacks.

  ## Filling an athanor

  An athanor holds no entries until the Compendium fills it:
  the seed bundle copied in and registered, the published closure pulled,
  the agents indexed. Identity owns the athanor's claim and the readiness
  written on the row (`Sanctum.Provisioning`), and asks for the fill
  through `fill/4`, the one upward call this port carries that writes.
  The implementation calls back down into `Sanctum.Provisioning` for the
  claim, so `fill/4` is asked with no transaction open and no lock held.

  The implementation is written at boot: `Cyfr.Application` installs it
  with `install!/1`, and `impl!/0` reads it.

  ## Unavailable is not absent, and neither is denied

  Every call answers `{:error, :entry_facts_unavailable}` when no
  implementation is installed, which is a different word from
  `{:error, :not_found}` (the athanor holds no such entry) and from
  every refusal `Sanctum.Consent.Authz` renders. A decision taken while
  the facts cannot be read refuses, and the caller can tell which of the
  three happened — an unreadable athanor must never read as an entry that
  does not exist, and neither must read as a denial. `impl!/0`, which a
  caller asks only when it needs the module itself, raises
  `Sanctum.Consent.Entries.NotInstalledError` instead, and so does
  `fill/4`: an athanor nothing can fill is a boot that wired no port, not
  an athanor that failed.
  """

  alias Sanctum.Context

  @doc "Whether an entry-facts read could not answer, distinct from absence or damage."
  defguard is_outage(reason)
           when reason in [
                  :database_error,
                  :unavailable,
                  :projection_unavailable,
                  :entry_facts_unavailable
                ]

  defmodule NotInstalledError do
    @moduledoc """
    Raised by `Sanctum.Consent.Entries.impl!/0` when nothing has
    installed the entry-facts port.
    """

    defexception message:
                   "Sanctum.Consent.Entries has no installed implementation: nothing " <>
                     "called Sanctum.Consent.Entries.install!/1. The entry facts " <>
                     "Sanctum reads cannot be read until boot installs one."
  end

  # The port's own term, written once at boot.
  @key {__MODULE__, :impl}

  @doc """
  The registry row a ref names: the exact version when `version` is one,
  the newest published otherwise. One callback rather than two because a
  pinned ref and a versionless one are the same question asked of the
  same table, and a caller that checked only the newest would admit a
  pinned ref whose own version is gone.
  """
  @callback get_entry(
              Context.t(),
              String.t(),
              String.t() | nil,
              String.t() | nil,
              String.t() | nil
            ) :: {:ok, map()} | {:error, term()}

  @doc """
  What the release the frame of `ctx` runs is under the frame's rules,
  read from the frame's binding (its thread, reference and release
  digest, as the context carries them from the credential's row) by the
  one function that decides a frame's release: a shared thread's copy
  for a frame bound to one, the registry for any other. `{:ok, :desktop}`
  for a release that declares the canvas block, `{:ok, :app}` for any
  other, or `{:error, reason}`: the release moved, the rules refuse its
  declaration, or it cannot be read. The rules are the Compendium's, so
  a stream's admission asks for this verdict rather than reading a
  manifest, and never which registry holds it.
  """
  @callback frame_kind(Context.t()) :: {:ok, :desktop | :app} | {:error, term()}

  @doc """
  The default canvas of the person `ctx` names, in the athanor it works
  in, as a shared thread's page takes it (`Sanctum.SharedThreads.set_page/4`):
  the layout's `workspace` at its working version, or at the latest
  installed version for a canvas never opened, with its reference, its
  release digest, its manifest and its declaration. `{:error, reason}`
  when that version cannot be read: no such entry installed, or a
  manifest the rules refuse. Whether it is a
  canvas is the caller's check. The making of a shared thread asks it
  (`Sanctum.SharedThreads.create/3` and `pair/3`).
  """
  @callback default_canvas(Context.t()) ::
              {:ok,
               %{
                 reference: %{publisher: String.t(), name: String.t(), version: String.t()},
                 version_digest: String.t(),
                 manifest: map(),
                 declaration: Prima.Manifest.Tincture.t()
               }}
              | {:error, term()}

  @doc """
  Fill `athanor`, of the CYFR `instance`, with its entries, acting as
  `acting_ctx` (the person's context focused on the athanor, whose pull
  credential is used; nil fills as the server).

  `entry_kind` names who asked, as the athanor's claim records it.
  `"provision"` is the explicit verb: the attempt runs in the caller's
  process and the answer is the attempt's own — `{:ok, athanor}` filled,
  `{:error, :provisioning_busy}` while another attempt holds the athanor,
  `{:error, {:provisioning_failed, step, detail}}` with the failure on the
  row. `"sign_in"` runs the fill's local half in the caller's process,
  which waits on no registry, then starts the whole fill in the background,
  and answers `:ok` whatever the half's outcome. Every other kind is a
  hook no request path may wait on: the attempt is started in the
  background and `:ok` answers at once.
  """
  @callback fill(Prima.Instance.t(), map(), Context.t() | nil, String.t()) ::
              :ok | {:ok, map()} | {:error, term()}

  @doc """
  Install the port's implementation. Called once by `Cyfr.Application` at
  boot, before any entry fact is read.

  A module that does not export every callback is refused here, loudly,
  at boot, and the port is left as it was.
  """
  @spec install!(module()) :: module()
  def install!(module) when is_atom(module) do
    missing =
      for {name, arity} <- __MODULE__.behaviour_info(:callbacks),
          not (Code.ensure_loaded?(module) and function_exported?(module, name, arity)),
          do: "#{name}/#{arity}"

    if missing != [] do
      raise ArgumentError,
            "#{inspect(module)} does not implement Sanctum.Consent.Entries: missing " <>
              Enum.join(missing, ", ")
    end

    :persistent_term.put(@key, module)
    module
  end

  @doc """
  The installed implementation. Raises
  `Sanctum.Consent.Entries.NotInstalledError` when there is none; the
  calls below answer `{:error, :entry_facts_unavailable}` instead.
  """
  @spec impl!() :: module()
  def impl! do
    case installed() do
      nil -> raise NotInstalledError
      module -> module
    end
  end

  @doc "The newest registry row for a name, publisher and kind (`r`, `t` or `agent`)."
  @spec get_latest(Context.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def get_latest(%Context{} = ctx, name, publisher, type) when is_binary(name),
    do: get_entry(ctx, name, nil, publisher, type)

  @doc """
  The registry row a ref names — the exact version when it carries one,
  the newest published otherwise.
  """
  @spec get_entry(
          Context.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) :: {:ok, map()} | {:error, term()}
  def get_entry(%Context{} = ctx, name, version, publisher, type) when is_binary(name),
    do: call(& &1.get_entry(ctx, name, version, publisher, type))

  @doc """
  What the release the frame of `ctx` runs is under the frame's rules
  (`c:frame_kind/1`), a desktop or an app, or the refusal.
  `{:error, :entry_facts_unavailable}` when no implementation is
  installed: a verdict that cannot be asked is never read as one that
  was answered.
  """
  @spec frame_kind(Context.t()) :: {:ok, :desktop | :app} | {:error, term()}
  def frame_kind(%Context{frame: %{}} = ctx), do: call(& &1.frame_kind(ctx))

  @doc """
  The default canvas of the person `ctx` names (`c:default_canvas/1`).
  `{:error, :entry_facts_unavailable}` when no implementation is
  installed.
  """
  @spec default_canvas(Context.t()) :: {:ok, map()} | {:error, term()}
  def default_canvas(%Context{user_id: user_id, athanor_id: athanor_id} = ctx)
      when is_binary(user_id) and is_binary(athanor_id),
      do: call(& &1.default_canvas(ctx))

  @doc """
  Fill `athanor`, as `c:fill/4` describes. Raises
  `Sanctum.Consent.Entries.NotInstalledError` when no implementation is
  installed.
  """
  @spec fill(Prima.Instance.t(), map(), Context.t() | nil, String.t()) ::
          :ok | {:ok, map()} | {:error, term()}
  def fill(%Prima.Instance{} = instance, %{id: athanor_id} = athanor, acting_ctx, entry_kind)
      when is_binary(athanor_id) and (is_nil(acting_ctx) or is_struct(acting_ctx, Context)) and
             is_binary(entry_kind),
      do: impl!().fill(instance, athanor, acting_ctx, entry_kind)

  # An uninstalled port is an unreadable athanor, not an empty one: every
  # caller refuses on this word, and none of them may mistake it for
  # `:not_found`.
  defp call(fun) do
    case installed() do
      nil -> {:error, :entry_facts_unavailable}
      module -> fun.(module)
    end
  end

  defp installed, do: :persistent_term.get(@key, nil)
end
