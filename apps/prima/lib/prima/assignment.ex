# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Assignment do
  @moduledoc """
  What CYFR hands a worker to run one execution attempt, and what the
  runner presents to claim it (`c:Prima.HostAPI.attach/2`).

  `sign/2` JCS-encodes an assignment (`Prima.JCS`) and MACs the encoding with
  the assign key (`Prima.WorkerAuth.assign_key/1`). Only CYFR holds that key,
  so a worker cannot mint or alter an assignment. The token is
  `base64url(jcs) <> "." <> base64url(mac)`, both unpadded, and the same
  assignment always signs to the same token. An assignment `verify/3` would
  refuse as malformed does not sign: `sign/2` answers
  `{:error, :invalid_assignment}`.

  ## Fields (v1)

    * `v` — `1`.
    * `generation` — the control-plane generation it was issued under.
    * `service` — the id of the worker service it is dispatched to;
      `boot` — the boot of that worker service dispatch selected, which
      another boot of it refuses.
    * `member` — the boot of the control-plane member that issued it
      (`Prima.Boot.id/0`). It is the one member that holds this attempt's
      process and the one member that answers its host calls: every host
      call of this attempt names it in its header, and a member that is
      not the one named refuses the call. `host_url` — the base URL of
      that member's host API, where those calls are posted, or nil for a
      deployment that has not been told the address it is reached at,
      whose worker posts to the address it is configured with.
    * `issued_at`, `claim_by` — when it was issued, and the latest time a
      runner may claim it.
    * `execution_id`, `attempt`, `fence` — the attempt it runs.
    * `parent_execution_id` — the parent execution; nil for a root.
    * `root_execution_id` — the root of its execution tree.
    * `step` — the turn step that dispatched it, as its `id` and
      `generation`; nil when no turn step did.
    * `athanor_id` — the tenant.
    * `actor` — who it runs for, as its wire members alone
      (`Prima.Actor.Wire`): a wire actor is not a live actor, and nothing
      read from an assignment names a CYFR or carries an authority.
    * `authority` — its authority as `Prima.Authority.to_wire/1`'s map, which
      `Prima.Authority.from_wire/1` must accept. The encoding carries no
      null: a key whose value is nil is omitted at any depth, so a
      verified assignment's authority lacks those keys.
    * `reagent` — the reagent it runs: its `ref` (a canonical reagent
      reference, `r:`, `Prima.EntryRef`), the `digest` of its
      artifact, the `declared_needs` its manifest names (at most 256, each
      a manifest need name: a lowercase letter, then up to 31 lowercase
      letters, digits, `_` or `-`), its `activation_digest` (nil when
      it has none), and its `libraries`, present only when it has some:
      how many libraries are composed
      into its artifact, as registration proved from the artifact's bytes
      and its row carries beside the digest
      (`Prima.Manifest.Embeds.verify/2`), from 0 to
      `Prima.Manifest.Embeds.max/0`. The runner holds the run to one
      memory more than it and one total memory bound across them. None
      is written as no member: an assignment of a reagent without
      libraries spells as one did before the member existed, and 0
      written is refused, as a null is.
    * `input_digest` — `Prima.Digest.sha256/1` of the input bytes, the
      call document (`Prima.Call`), which travel beside the assignment.
    * `timeout_ms` — the run's timeout; `deadline` — its subtree's deadline;
      `lease_until` — when its lease expires.

  Times are Unix milliseconds. Every integer is at most 2^53 − 1, the
  greatest every JSON reader holds exactly and the bound the runner's
  control and relay wires hold theirs to (`Prima.RunnerControl`,
  `Prima.RunnerRelay`); one past it is refused. Identifiers and the
  reagent's reference are 1 to 256 bytes of printable ASCII without
  spaces, and digests are `sha256:` followed by 64 lowercase hex digits.

  ## Verifying

  `verify/3` answers the assignment or the first refusal, in this order:

    1. `:malformed` — the token is not two unpadded base64url parts, the
       second a 32-byte MAC;
    2. `:bad_mac` — the MAC is not the assign key's over the payload;
    3. `:unknown_version` — the payload is an object whose `v` is an
       integer other than `1`;
    4. `:malformed` — the payload is not a v1 assignment: not a JSON
       object, or a field unknown, missing or of the wrong type, which is
       refused, never defaulted;
    5. `:claim_expired` — `now` is past `claim_by`.

  The rest of a claim is the caller's: that the service and boot are the
  presenting worker service's, that the generation and the member are
  this member's, and that the attempt row is running at this fence and
  unclaimed.

  ## Reading

  A worker service holds no assign key, so it reads the assignment it is
  started with through `read/1`, which decodes the token's payload as
  `verify/3` does without checking its MAC or its claim deadline. What it
  answers authorizes nothing: CYFR verifies the token when the runner
  attaches.
  """

  alias Prima.Actor

  @enforce_keys [
    :generation,
    :service,
    :boot,
    :member,
    :issued_at,
    :claim_by,
    :execution_id,
    :attempt,
    :fence,
    :root_execution_id,
    :athanor_id,
    :actor,
    :authority,
    :reagent,
    :input_digest,
    :timeout_ms,
    :deadline,
    :lease_until
  ]
  defstruct @enforce_keys ++ [v: 1, parent_execution_id: nil, step: nil, host_url: nil]

  @typedoc "Unix milliseconds."
  @type time :: non_neg_integer()

  @type step :: %{id: String.t(), generation: non_neg_integer()}

  @typedoc "The reagent it runs; `libraries` only when it has some."
  @type reagent :: %{
          required(:ref) => String.t(),
          required(:digest) => String.t(),
          required(:declared_needs) => [String.t()],
          required(:activation_digest) => String.t() | nil,
          optional(:libraries) => pos_integer()
        }

  @type t :: %__MODULE__{
          v: 1,
          generation: pos_integer(),
          service: String.t(),
          boot: String.t(),
          member: String.t(),
          host_url: String.t() | nil,
          issued_at: time(),
          claim_by: time(),
          execution_id: String.t(),
          attempt: String.t(),
          fence: pos_integer(),
          parent_execution_id: String.t() | nil,
          root_execution_id: String.t(),
          step: step() | nil,
          athanor_id: String.t(),
          actor: Actor.Wire.t(),
          authority: map(),
          reagent: reagent(),
          input_digest: String.t(),
          timeout_ms: pos_integer(),
          deadline: time(),
          lease_until: time()
        }

  @typedoc "A signed assignment."
  @type token :: String.t()

  @type refusal :: :malformed | :bad_mac | :unknown_version | :claim_expired

  @fields [
    v: :version,
    generation: :pos_integer,
    service: :id,
    boot: :id,
    member: :id,
    host_url: {:optional, :host_url},
    issued_at: :time,
    claim_by: :time,
    execution_id: :id,
    attempt: :id,
    fence: :pos_integer,
    parent_execution_id: {:optional, :id},
    root_execution_id: :id,
    step: {:optional, :step},
    athanor_id: :id,
    actor: :actor,
    authority: :authority,
    reagent: :reagent,
    input_digest: :digest,
    timeout_ms: :pos_integer,
    deadline: :time,
    lease_until: :time
  ]
  @wire_keys Enum.map(@fields, fn {name, _type} -> Atom.to_string(name) end)
  @reagent_keys ~w(ref digest declared_needs activation_digest libraries)

  @id ~r/\A[\x21-\x7E]{1,256}\z/
  @digest ~r/\Asha256:[0-9a-f]{64}\z/
  @need ~r/\A[a-z][a-z0-9_-]{0,31}\z/
  @max_list 256

  # 2^53 − 1: every integer up to it is exact in an IEEE 754 double.
  @max_integer 9_007_199_254_740_991

  @claim_window_ms 30_000

  @doc """
  How long after issue a runner may claim an assignment, in milliseconds:
  `claim_by` is `issued_at` plus this, and a `start` request that has not
  been answered within it is not retried but reconciled against the
  attempt's claim.
  """
  @spec claim_window_ms() :: pos_integer()
  def claim_window_ms, do: @claim_window_ms

  @doc "The token for `assignment`, MAC'd with the assign key."
  @spec sign(t(), binary()) :: {:ok, token()} | {:error, :invalid_assignment | Prima.JCS.error()}
  def sign(%__MODULE__{} = assignment, assign_key) when is_binary(assign_key) do
    wire = to_wire(assignment)

    with :ok <- decodable(wire),
         {:ok, payload} <- Prima.JCS.encode(wire) do
      {:ok, encode64(payload) <> "." <> encode64(mac(assign_key, payload))}
    end
  end

  @doc "The assignment a token carries, verified with the assign key at `now` (Unix ms)."
  @spec verify(term(), binary(), integer()) :: {:ok, t()} | {:error, refusal()}
  def verify(token, assign_key, now) when is_binary(assign_key) and is_integer(now) do
    with {:ok, payload, mac} <- split(token),
         :ok <- authentic(assign_key, payload, mac),
         {:ok, wire} <- json_object(payload),
         :ok <- known_version(wire),
         {:ok, assignment} <- decode(wire),
         :ok <- claimable(assignment, now) do
      {:ok, assignment}
    end
  end

  @doc """
  The assignment a token carries, without verifying its MAC or its claim
  deadline. Refused, as `verify/3` refuses them: `:malformed` and
  `:unknown_version`.
  """
  @spec read(term()) :: {:ok, t()} | {:error, :malformed | :unknown_version}
  def read(token) do
    with {:ok, payload, _mac} <- split(token),
         {:ok, wire} <- json_object(payload),
         :ok <- known_version(wire) do
      decode(wire)
    end
  end

  # ============================================================================
  # Token
  # ============================================================================

  defp split(token) when is_binary(token) do
    with [payload64, mac64] <- String.split(token, "."),
         {:ok, payload} <- Base.url_decode64(payload64, padding: false),
         {:ok, <<_::binary-size(32)>> = mac} <- Base.url_decode64(mac64, padding: false),
         ^token <- encode64(payload) <> "." <> encode64(mac) do
      {:ok, payload, mac}
    else
      _ -> {:error, :malformed}
    end
  end

  defp split(_token), do: {:error, :malformed}

  defp authentic(assign_key, payload, mac) do
    if :crypto.hash_equals(mac(assign_key, payload), mac), do: :ok, else: {:error, :bad_mac}
  end

  defp json_object(payload) do
    case Jason.decode(payload) do
      {:ok, %{} = wire} -> {:ok, wire}
      _ -> {:error, :malformed}
    end
  end

  defp known_version(%{"v" => 1}), do: :ok
  defp known_version(%{"v" => v}) when is_integer(v), do: {:error, :unknown_version}
  defp known_version(_wire), do: {:error, :malformed}

  defp claimable(%__MODULE__{claim_by: claim_by}, now) when now <= claim_by, do: :ok
  defp claimable(_assignment, _now), do: {:error, :claim_expired}

  defp mac(key, payload), do: :crypto.mac(:hmac, :sha256, key, payload)
  defp encode64(bytes), do: Base.url_encode64(bytes, padding: false)

  # ============================================================================
  # Wire
  # ============================================================================

  defp to_wire(assignment) do
    Enum.reduce(@fields, %{}, fn {name, type}, wire ->
      case write(type, Map.fetch!(assignment, name)) do
        nil -> wire
        value -> Map.put(wire, Atom.to_string(name), value)
      end
    end)
  end

  defp write({:optional, type}, value), do: write(type, value)
  defp write(:actor, %Actor.Wire{} = actor), do: Actor.to_wire(actor)
  defp write(:authority, %{} = authority), do: without_nil(authority)

  defp write(:step, %{id: id, generation: generation}),
    do: %{"id" => id, "generation" => generation}

  defp write(:reagent, %{ref: ref, digest: digest, declared_needs: needs} = c) do
    %{"ref" => ref, "digest" => digest, "declared_needs" => needs}
    |> without_nil_member("activation_digest", Map.get(c, :activation_digest))
    |> without_nil_member("libraries", libraries_member(Map.get(c, :libraries, 0)))
  end

  defp write(_type, value), do: value

  defp without_nil(%{} = map) when not is_struct(map),
    do: for({key, value} <- map, value != nil, into: %{}, do: {key, without_nil(value)})

  defp without_nil(list) when is_list(list), do: Enum.map(list, &without_nil/1)
  defp without_nil(value), do: value

  # No libraries is no member; any other count is written as it is, and
  # the read refuses one past the bound.
  defp libraries_member(0), do: nil
  defp libraries_member(count), do: count

  defp without_nil_member(map, _key, nil), do: map
  defp without_nil_member(map, key, value), do: Map.put(map, key, value)

  defp decodable(wire) do
    case decode(wire) do
      {:ok, _assignment} -> :ok
      {:error, :malformed} -> {:error, :invalid_assignment}
    end
  end

  defp decode(wire) do
    with [] <- Map.keys(wire) -- @wire_keys,
         {:ok, fields} <- read_fields(wire) do
      {:ok, struct!(__MODULE__, fields)}
    else
      _ -> {:error, :malformed}
    end
  end

  defp read_fields(wire) do
    Enum.reduce_while(@fields, {:ok, []}, fn {name, type}, {:ok, fields} ->
      case read_member(type, Map.fetch(wire, Atom.to_string(name))) do
        {:ok, value} -> {:cont, {:ok, [{name, value} | fields]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp read_member({:optional, _type}, :error), do: {:ok, nil}
  defp read_member({:optional, type}, {:ok, value}), do: read(type, value)
  defp read_member(_type, :error), do: :error
  defp read_member(type, {:ok, value}), do: read(type, value)

  defp read(:version, 1), do: {:ok, 1}

  defp read(:pos_integer, value) when is_integer(value) and value in 1..@max_integer//1,
    do: {:ok, value}

  defp read(:time, value) when is_integer(value) and value in 0..@max_integer//1,
    do: {:ok, value}

  defp read(:id, value) when is_binary(value), do: matching(@id, value)

  # The address is carried exactly as a route is appended to it, so the
  # only form that verifies is the one `Prima.WorkerWire.host_url/1`
  # answers: a trailing slash or a path is refused rather than trimmed.
  defp read(:host_url, value) do
    if Prima.WorkerWire.host_url(value) == {:ok, value}, do: {:ok, value}, else: :error
  end

  defp read(:digest, value) when is_binary(value), do: matching(@digest, value)

  defp read(:step, %{"id" => id, "generation" => generation} = step)
       when map_size(step) == 2 and is_integer(generation) and generation in 0..@max_integer//1 do
    with {:ok, id} <- read(:id, id), do: {:ok, %{id: id, generation: generation}}
  end

  defp read(:actor, value) do
    case Actor.from_wire(value) do
      {:ok, actor} -> {:ok, actor}
      {:error, :invalid_actor} -> :error
    end
  end

  defp read(:authority, %{} = authority) when not is_struct(authority) do
    case Prima.Authority.from_wire(authority) do
      {:ok, _authority} -> {:ok, authority}
      {:error, _reason} -> :error
    end
  end

  defp read(:reagent, %{"ref" => ref, "declared_needs" => needs} = reagent)
       when is_binary(ref) and is_list(needs) and length(needs) <= @max_list do
    with [] <- Map.keys(reagent) -- @reagent_keys,
         true <- canonical_ref?(ref),
         {:ok, digest} <- read(:digest, Map.get(reagent, "digest")),
         true <- Enum.all?(needs, &(is_binary(&1) and Regex.match?(@need, &1))),
         {:ok, activation_digest} <-
           read_member({:optional, :digest}, Map.fetch(reagent, "activation_digest")),
         {:ok, libraries} <- read_libraries(Map.fetch(reagent, "libraries")) do
      {:ok,
       %{
         ref: ref,
         digest: digest,
         declared_needs: needs,
         activation_digest: activation_digest
       }
       |> with_libraries(libraries)}
    else
      _ -> :error
    end
  end

  defp read(_type, _value), do: :error

  # Absent is none; present is 1 up to the bound, never 0.
  defp read_libraries(:error), do: {:ok, 0}

  defp read_libraries({:ok, count}) when is_integer(count) do
    if count in 1..Prima.Manifest.Embeds.max()//1, do: {:ok, count}, else: :error
  end

  defp read_libraries({:ok, _other}), do: :error

  defp with_libraries(reagent, 0), do: reagent
  defp with_libraries(reagent, count), do: Map.put(reagent, :libraries, count)

  defp matching(regex, value), do: if(Regex.match?(regex, value), do: {:ok, value}, else: :error)

  # A reference names its reagent once, as `Prima.EntryRef` spells it:
  # an assignment runs a reagent, never a tincture or a grant source.
  defp canonical_ref?(ref) do
    with true <- Regex.match?(@id, ref),
         {:ok, %Prima.EntryRef{kind: "r"} = parsed} <- Prima.EntryRef.parse(ref) do
      Prima.EntryRef.to_string(parsed) == ref
    else
      _ -> false
    end
  end
end
