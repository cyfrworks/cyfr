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
      reduced by `routing_host/1`, as a description's address is. On the
      proxy listener it is the host the trusted proxy forwards; no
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
  A host name's routing key, which a request's host and a description's
  address are both reduced to: lowercased, with no port and one trailing
  dot dropped. An IPv6 literal is bracketed, as a request's host carries
  it, whether it arrives bracketed or bare, as `URI` gives an origin's
  host. Two origins that differ only by port share one key.

  Only a well-formed authority has a key: a host of non-empty labels of
  letters, digits, `-` and `_`, or a bracketed IPv6 literal, either
  followed by nothing or by a colon and digits. Anything else (an empty
  label, a port that is not digits, text after the bracket) is `""`,
  which no CYFR's address has, so it routes nowhere.
  """
  @spec routing_host(String.t()) :: String.t()
  def routing_host(host) when is_binary(host),
    do: host |> String.trim() |> String.downcase() |> key()

  defp key("[" <> rest) do
    with [literal, after_bracket] <- String.split(rest, "]", parts: 2),
         true <- port?(after_bracket),
         true <- ipv6?(literal) do
      "[" <> literal <> "]"
    else
      _malformed -> ""
    end
  end

  defp key(host) do
    case String.split(host, ":") do
      [name] -> name(name)
      [name, port] -> if port?(":" <> port), do: name(name), else: ""
      # A bare IPv6 literal, as `URI` gives an origin's host: no port
      # can follow one without its brackets.
      _literal -> if ipv6?(host), do: "[" <> host <> "]", else: ""
    end
  end

  defp port?(""), do: true
  defp port?(":" <> digits), do: digits =~ ~r/\A[0-9]+\z/
  defp port?(_other), do: false

  defp ipv6?(literal),
    do: match?({:ok, _}, :inet.parse_ipv6strict_address(String.to_charlist(literal)))

  defp name(name) do
    name = String.replace_suffix(name, ".", "")
    labels = String.split(name, ".")
    if Enum.all?(labels, &(&1 =~ ~r/\A[a-z0-9_-]+\z/)), do: name, else: ""
  end
end
