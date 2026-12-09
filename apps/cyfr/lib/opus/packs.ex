# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Packs do
  @moduledoc """
  The packs a program session mounts: the port through which Opus reads
  the person's Aqua packs without naming Aqua (`Opus.Programs.Session`).
  Aqua implements it (`Aqua.Files.Packs`) and `Cyfr.Application`
  installs the implementation at boot with `install!/1`.

  `digest/2` is the set's digest of the athanor's packs, read from the
  units' rows alone; `view/3` the packs that digest names with the archive
  a keeper's copy of them is put by, or `{:moved, current}` once the
  store has moved on. Each answers for the caller's own athanor alone.

  ## Fail closed

  `impl!/0` raises `Opus.Packs.NotInstalledError` when nothing has been
  installed: a session that cannot read the packs must not start as
  though the person had none.
  """

  alias Sanctum.Context

  defmodule NotInstalledError do
    @moduledoc """
    Raised by `Opus.Packs.impl!/0` when nothing has installed the packs
    port.
    """

    defexception message:
                   "Opus.Packs has no installed implementation: nothing called " <>
                     "Opus.Packs.install!/1. A program session cannot mount the packs " <>
                     "until boot installs one."
  end

  # The port's own term, written once at boot and read by every session
  # that mounts the packs.
  @key {__MODULE__, :impl}

  @doc "The set's digest of `athanor`'s packs, read from the units' rows alone."
  @callback digest(Context.t(), athanor :: String.t()) :: {:ok, String.t()} | {:error, term()}

  @doc "The packs `digest` names and their archive, or `{:moved, current}`."
  @callback view(Context.t(), athanor :: String.t(), digest :: String.t()) ::
              {:ok, map()} | {:moved, String.t()} | {:error, term()}

  @doc """
  Install the port's implementation. Called once by `Cyfr.Application` at
  boot, before any program session starts.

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
            "#{inspect(module)} does not implement Opus.Packs: missing " <>
              Enum.join(missing, ", ")
    end

    :persistent_term.put(@key, module)
    module
  end

  @doc """
  The installed implementation. Raises `Opus.Packs.NotInstalledError`
  when there is none.
  """
  @spec impl!() :: module()
  def impl! do
    case :persistent_term.get(@key, nil) do
      nil -> raise NotInstalledError
      module -> module
    end
  end
end
