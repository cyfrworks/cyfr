# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ComponentId do
  @moduledoc """
  Canonical entry identity hash.

  The id is `comp_<16 hex>` where the hex is the first 8 bytes of
  `sha256("<athanor_id>:<publisher>:<kind>:<name>:<version>")`, the
  entry's key in its order (`Prima.ComponentPath`). The kind is its
  letter, so a reagent and a tincture of one name and version are two
  ids. The publisher is normalized through
  `Compendium.ComponentPath.normalize_publisher/1` (the same chokepoint
  the on-disk path uses), so the id can never diverge from the entry's
  storage path. The athanor id is taken as given — there is no sentinel a
  missing one could stand for, so it must be resolved.

  Every id is computed through this one function so producers can never
  diverge — the same coordinate hashed two ways in two places would mint
  two different ids for one entry.
  """

  alias Compendium.ComponentPath

  @doc "Compute the canonical `comp_<hash>` id for an entry's coordinate."
  @spec compute(String.t(), String.t() | nil, String.t(), String.t(), String.t()) :: String.t()
  def compute(kind, publisher, name, version, athanor_id)
      when is_binary(kind) and is_binary(name) and is_binary(version) and
             is_binary(athanor_id) and athanor_id != "" do
    :ok = Prima.ComponentRef.validate_kind(kind)
    publisher = ComponentPath.normalize_publisher(publisher)

    hash =
      "#{athanor_id}:#{publisher}:#{kind}:#{name}:#{version}"
      |> Prima.Digest.sha256_hex()
      |> binary_part(0, 16)

    "comp_#{hash}"
  end
end
