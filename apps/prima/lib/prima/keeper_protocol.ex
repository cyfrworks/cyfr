# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.KeeperProtocol do
  @moduledoc """
  What the control plane holds a program's definition to before Locus's
  keeper sees it: the ceilings of a spawn's request, the hosts a spawn may
  name, the variable names no spawn's `env` may carry, a terminal's
  largest size, the id grammar a place and a pool report's subject take,
  and the largest reading a report carries.

  The wire itself, between `cyfr-locus` (`apps/locus/keeper`) and the Go
  roles it starts, is defined once, in Go: `internal/protocol`, held to
  `tests/fixtures/keeper_protocol.json`. This module's values are that
  vector's `request_bounds`, `reserved_env` and `reserved_env_prefixes`,
  which its test reads.
  """

  # The keeper's request bounds and reserved names
  # (`apps/locus/keeper/internal/protocol`); the vectors' `request_bounds`
  # and `reserved_env` pin both sides to the same ones.
  @max_args 256
  @max_env 256
  @max_value_bytes 32 * 1024
  @max_spec_bytes 256 * 1024
  @max_grace_ms 60_000
  @max_socket_path 107
  @max_home_bytes 1024 * 1024 * 1024 * 1024 * 1024
  @max_athanor_bytes 1024 * 1024 * 1024 * 1024 * 1024
  @max_hosts 32
  @max_pty_size 1000
  @max_pack_part_bytes 524_288
  @max_pack_seq 65_536
  @reserved_env ~w(PATH HOME USER LOGNAME SHELL TMPDIR PWD)
  @reserved_env_prefixes ~w(CYFR_ LOCUS_ KEEPER_)

  # A measured spawn's or home's bytes: the largest integer JSON carries exactly.
  @max_measured_bytes 9_007_199_254_740_991

  @id ~r/\A[A-Za-z0-9._:-]{1,64}\z/

  @doc "Whether `value` is of the id grammar a place, a request and a subject take."
  @spec id?(term()) :: boolean()
  def id?(value), do: is_binary(value) and Regex.match?(@id, value)

  @doc "The largest count of bytes a reading carries, the largest integer JSON holds exactly."
  @spec max_measured_bytes() :: pos_integer()
  def max_measured_bytes, do: @max_measured_bytes

  @doc """
  A request's ceilings: the most argv and env entries, the most bytes of
  one value, of argv and env together and of an attach path, the longest
  grace a release may ask for, the most a kept home's `home_max_bytes` and
  a session's place's `athanor_max_bytes` may be, the most hosts a spawn
  may name and the most rows or columns a terminal may have.
  """
  @spec request_bounds() :: %{atom() => non_neg_integer()}
  def request_bounds do
    %{
      max_args: @max_args,
      max_env: @max_env,
      max_value_bytes: @max_value_bytes,
      max_spec_bytes: @max_spec_bytes,
      max_grace_ms: @max_grace_ms,
      max_socket_path_bytes: @max_socket_path,
      max_home_bytes: @max_home_bytes,
      max_athanor_bytes: @max_athanor_bytes,
      max_hosts: @max_hosts,
      max_pty_size: @max_pty_size,
      max_pack_part_bytes: @max_pack_part_bytes,
      max_pack_seq: @max_pack_seq
    }
  end

  @doc """
  Whether `hosts` is a spawn's network list as the keeper takes it: 1 to
  `max_hosts` (`request_bounds/0`) distinct exact hostnames
  (`Prima.Destination.exact_host?/1`). A program's row and the backends
  wire hold their `hosts` to this rule.
  """
  @spec valid_hosts?(term()) :: boolean()
  def valid_hosts?(hosts) do
    is_list(hosts) and hosts != [] and length(hosts) <= @max_hosts and
      Enum.all?(hosts, &Prima.Destination.exact_host?/1) and Enum.uniq(hosts) == hosts
  end

  @doc "The variable names no spawn's `env` may carry."
  @spec reserved_env_names() :: [String.t()]
  def reserved_env_names, do: @reserved_env

  @doc "The variable name prefixes no spawn's `env` may carry."
  @spec reserved_env_prefixes() :: [String.t()]
  def reserved_env_prefixes, do: @reserved_env_prefixes

  @doc "The most rows or columns a spawn's terminal may have."
  @spec max_pty_size() :: pos_integer()
  def max_pty_size, do: @max_pty_size
end
