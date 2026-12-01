# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Route do
  @moduledoc """
  What a request or a socket arrives with, before any CYFR is chosen: the
  listener's entry, the request's host and, on the tunnel, the peer's key.
  The resolver (`Cyfr.Instances.Resolver`) turns it into one live CYFR or
  a refusal.

    * `entry` — `:loopback`, the machine's own listener, whose host
      decides nothing; `:proxy`, the listener a trusted proxy forwards to;
      `:tunnel`, the link's socket.
    * `host` — the request's host as the routing key: `conn.host`,
      lowercased, with no port and no trailing dot (`routing_host/1`). On
      the proxy listener it is the host the trusted proxy forwards; no
      `x-forwarded-host` is ever read. The routing key is the host name
      alone: a CYFR's external origin, port included, is always its
      description's and never one built from the request.
    * `peer` — the peer's key on the tunnel, `nil` elsewhere.
  """

  @enforce_keys [:entry, :host]
  defstruct [:entry, :host, peer: nil]

  @typedoc "The listener a request arrived on."
  @type entry :: :loopback | :proxy | :tunnel

  @type t :: %__MODULE__{entry: entry(), host: String.t(), peer: binary() | nil}

  @entries [:loopback, :proxy, :tunnel]

  @doc "The listeners a route can name."
  @spec entries() :: [entry()]
  def entries, do: @entries

  @doc """
  The route for `entry`, `host` as the request names it and `peer`: the
  host is reduced to its routing key here, so no two callers spell it
  apart.
  """
  @spec new(entry(), String.t(), binary() | nil) :: t()
  def new(entry, host, peer \\ nil)
      when entry in @entries and is_binary(host) and (is_binary(peer) or is_nil(peer)),
      do: %__MODULE__{entry: entry, host: routing_host(host), peer: peer}

  @doc """
  A host name's routing key: lowercased, with no port and no trailing
  dot. A bracketed IPv6 literal keeps its brackets and loses its port.
  Two origins that differ only by port share one key.
  """
  @spec routing_host(String.t()) :: String.t()
  def routing_host(host) when is_binary(host) do
    host
    |> String.trim()
    |> String.downcase()
    |> drop_port()
    |> String.trim_trailing(".")
  end

  defp drop_port("[" <> _ = bracketed) do
    case String.split(bracketed, "]", parts: 2) do
      [literal, _port] -> literal <> "]"
      [_unclosed] -> bracketed
    end
  end

  defp drop_port(host) do
    case String.split(host, ":") do
      [name, _port] -> name
      # No port, or a bare IPv6 literal, which only a bracket separates
      # from a port.
      _other -> host
    end
  end
end
