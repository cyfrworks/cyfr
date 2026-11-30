# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WIT do
  @moduledoc """
  CYFR's WIT, `cyfr:host@1.0.0`, embedded at compile time: the one source
  the scaffolder and the Locus build sandbox give a reagent's crate, as its
  `wit/deps/cyfr-host/` folder.

  WIT is the host ABI: a guest built against definitions the running host
  does not implement cannot work, so the definitions ship inside the
  release rather than being read from disk at runtime. The repo's `wit/`
  stays the editable source (each file is an `@external_resource`, so
  editing one recompiles this module). It holds only what CYFR offers a
  reagent; a reagent's own interfaces are its crate's, and nothing here
  reads them.
  """

  @wit_root Path.expand("../../../../wit", __DIR__)

  # arca:bypass-ok=C — compile-time embed of the tracked wit/ tree. The
  # Path.wildcard + File.read! calls below run only at module compilation;
  # runtime never touches the filesystem for WIT.
  files = [@wit_root, "*.wit"] |> Path.join() |> Path.wildcard()

  # Fail the COMPILE, not the first build at runtime: an empty embed means
  # the wit/ tree was absent from the build context, and a release without
  # its ABI must never ship.
  if files == [] do
    raise "Prima.WIT: no WIT files found under #{@wit_root} — " <>
            "is wit/ present in the build context?"
  end

  for file <- files, do: @external_resource(file)

  # arca:bypass-ok=C — compile-time embed.
  @wit_files Enum.map(files, &{[Path.basename(&1)], File.read!(&1)})

  @doc """
  The folder a reagent's crate keeps CYFR's WIT in, under its `wit/`.
  """
  @spec deps_dir() :: [String.t()]
  def deps_dir, do: ["deps", "cyfr-host"]

  @doc """
  The embedded WIT files of `cyfr:host`, as `{relative_segments, content}`
  pairs relative to `deps_dir/0`.
  """
  @spec files() :: [{[String.t()], binary()}]
  def files, do: @wit_files

  @doc "The world a reagent's own world includes."
  @spec world() :: String.t()
  def world, do: "cyfr:host/reagent@1.0.0"
end
