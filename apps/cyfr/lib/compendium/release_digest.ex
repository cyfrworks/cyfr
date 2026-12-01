# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Compendium.ReleaseDigest do
  @moduledoc """
  The activation identity of a published release: its artifact bytes bound
  to the security-relevant part of its manifest.

  The plain `digest` column hashes artifact bytes alone, so an entry can
  keep its digest while its manifest declares new capabilities — the
  digest covers no manifest. A release digest closes that: it hashes the
  artifact digest together with the canonicalized manifest blocks that
  decide what the entry may do, so any change to declared capability
  produces a new identity.

  ## The security-relevant subset

  | Block | Why it is in |
  |---|---|
  | `dependencies` | which entries this one may reach |
  | `embeds` | the libraries composed into it, each pinned by digest, whose count sets how many memories its run may hold |
  | `needs` | named roles the operator satisfies with vault entries |
  | `caps` | the declared capability ask the operator consents to |

  Registration rejects `setup`, `oauth` and `wasi` blocks.

  Everything else — description, examples, tags — is presentational
  and deliberately excluded, so re-describing a release does not change its
  activation identity. Absent blocks are omitted rather than nulled, since
  the canonical domain has no null (`Prima.JCS`).

  Canonicalization is `Prima.JCS`, whose restricted domain refuses floats.
  A manifest carrying a float in one of these blocks therefore cannot be
  published — fail-closed by construction rather than by a separate check.
  """

  alias Prima.JCS

  # Include only supported manifest fields in the digest.
  @security_blocks ~w(dependencies embeds needs caps)

  @type error :: {:invalid_manifest, JCS.error()} | {:invalid_artifact_digest, term()}

  @doc """
  Compute the release digest from an artifact digest and a decoded manifest.

  `manifest` may be `nil` (an entry may ship without one); the subset is
  then empty and the digest still binds the artifact.

  ## Examples

      iex> {:ok, digest} = Compendium.ReleaseDigest.compute("sha256:abc", nil)
      iex> String.starts_with?(digest, "sha256:")
      true

      iex> Compendium.ReleaseDigest.compute("sha256:abc", %{"caps" => %{"limits" => %{"timeout" => 1.5}}})
      {:error, {:invalid_manifest, {:invalid_value, ["caps", "limits", "timeout"], :float_not_permitted}}}
  """
  @spec compute(String.t(), map() | nil) :: {:ok, String.t()} | {:error, error()}
  def compute(artifact_digest, manifest)

  def compute(artifact_digest, _manifest)
      when not is_binary(artifact_digest) or artifact_digest == "" do
    {:error, {:invalid_artifact_digest, artifact_digest}}
  end

  def compute(artifact_digest, nil), do: compute(artifact_digest, %{})

  def compute(artifact_digest, manifest) when is_map(manifest) do
    subset = Map.take(manifest, @security_blocks)

    case JCS.encode(subset) do
      {:ok, canonical} -> {:ok, Prima.Digest.sha256(artifact_digest <> canonical)}
      {:error, reason} -> {:error, {:invalid_manifest, reason}}
    end
  end

  def compute(_artifact_digest, manifest), do: {:error, {:invalid_manifest, manifest}}
end
