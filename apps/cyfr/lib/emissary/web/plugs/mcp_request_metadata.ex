# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.Plugs.MCPRequestMetadata do
  @moduledoc """
  The request metadata every MCP request carries, and the rules it must satisfy.

  "Request Metadata" is the specification's own name for this. With no
  handshake, each request declares its protocol version and client capabilities
  in `params._meta` and mirrors the routed fields into `Mcp-Method` /
  `Mcp-Name`. Header and body must agree — a header a gateway can route on is
  only safe if it cannot disagree with what the server will execute.

  This is the protocol's whole per-request contract, not a check bolted on
  beside it: there is nowhere else the version, the declared capabilities or the
  mirrored headers are established. It is a plug because two of the three are
  HTTP headers, and because a violation must answer `400` before any handler
  runs.

  It sits after `CyfrWeb.Plugs.Authenticate`, which carries no protocol
  knowledge and also serves routes that do not speak MCP. Keeping the two apart
  is what stops a non-JSON-RPC endpoint from inheriting these rules along with
  its credential handling.

  ## A confirmation's repeat

  A `tools/call` repeats a sensitive change under
  `params._meta["cyfr/confirmationId"]`, whose value
  is the secret id the `confirmation_required` signal answered. The secret
  rides the request metadata because no request-log row records it; its key
  is in the redaction vocabulary (`Prima.Sanitizer`), so no log line does
  either. A present value that is not spelled as a secret, `cnf_` and 43
  base64url characters, is refused `-32602` at `400` on any message, before
  any handler runs, so a mistyped value never reads as no repeat and opens a
  new record; the refusal never echoes the value. A well-spelled value is
  assigned as `:mcp_confirmation_id`, which
  `Emissary.Web.MCPController` carries into a `tools/call`'s context alone.

  ## A confirmation's withdrawal

  `params._meta["cyfr/confirmationWithdraw"]`, `true` beside a
  well-spelled `cyfr/confirmationId`, asks for the request that secret
  names to be withdrawn rather than repeated: it is assigned as
  `:mcp_confirmation_withdraw`, and the controller withdraws instead of
  calling (`Sanctum.Consent.withdraw/1`). Any other value, or `true` with
  no confirmation named, is refused `-32602` at `400` before any handler
  runs, so a malformed withdrawal never runs the call it names.
  """

  import Plug.Conn

  alias Prima.MCP.Protocol

  @confirmation_id_key Protocol.meta_confirmation_id_key()
  @confirmation_withdraw_key Protocol.meta_confirmation_withdraw_key()

  def init(opts), do: opts

  def call(conn, _opts) do
    body = conn.body_params

    cond do
      not (is_map(body) and not is_struct(body)) ->
        conn

      is_nil(body["id"]) ->
        # A notification, not a request. This revision defines no header
        # requirement for them, and a notification carries no id to answer an
        # error on. A malformed confirmation is refused all the same.
        check_confirmation_id(conn, body)

      true ->
        with %Plug.Conn{halted: false} = conn <- check_declared_version(conn, body),
             %Plug.Conn{halted: false} = conn <- check_client_capabilities(conn, body),
             %Plug.Conn{halted: false} = conn <- check_mirrored_headers(conn, body) do
          check_confirmation_id(conn, body)
        end
    end
  end

  # The secret a repeat names, checked for its spelling alone: whether it
  # names a record of this caller's is the deciding site's question
  # (`Sanctum.Consent.Authz`). The value is never written into the refusal.
  defp check_confirmation_id(conn, body) do
    case meta_value(body, @confirmation_id_key) do
      :none ->
        check_withdraw(conn, body)

      {:ok, id} when is_binary(id) ->
        if Prima.CredentialShape.match?(:confirmation_secret, id),
          do: conn |> assign(:mcp_confirmation_id, id) |> check_withdraw(body),
          else: refuse_confirmation_id(conn)

      {:ok, _not_a_string} ->
        refuse_confirmation_id(conn)
    end
  end

  # A withdrawal is `true`, beside the secret of the request it withdraws.
  defp check_withdraw(conn, body) do
    case meta_value(body, @confirmation_withdraw_key) do
      :none ->
        conn

      {:ok, true} when is_map_key(conn.assigns, :mcp_confirmation_id) ->
        assign(conn, :mcp_confirmation_withdraw, true)

      {:ok, _other} ->
        reject(
          conn,
          :invalid_params,
          "#{@confirmation_withdraw_key} in params._meta must be true, beside the " <>
            "#{@confirmation_id_key} of the request it withdraws."
        )
    end
  end

  defp meta_value(%{"params" => %{"_meta" => %{} = meta}}, key) do
    case Map.fetch(meta, key) do
      {:ok, value} -> {:ok, value}
      :error -> :none
    end
  end

  defp meta_value(_body, _key), do: :none

  defp refuse_confirmation_id(conn),
    do:
      reject(
        conn,
        :invalid_params,
        "#{@confirmation_id_key} in params._meta must be the id a confirmation_required " <>
          "answer carried: cnf_ and 43 base64url characters."
      )

  # `clientCapabilities` is a required `_meta` field, and a missing required
  # field is `-32602`.
  #
  # It is not decoration. A stateless protocol has no handshake in which to learn
  # what the caller can do, so the server may never assume a capability the
  # request did not declare — which is what makes it safe to *offer* a client
  # something like an elicitation. Accepting requests that omit it would leave
  # the server guessing, and guessing wrong means asking a client for input it
  # has no way to supply.
  defp check_client_capabilities(conn, body) do
    case get_in(body, ["params", "_meta", Protocol.meta_client_capabilities_key()]) do
      caps when is_map(caps) ->
        assign(conn, :mcp_client_capabilities, caps)

      nil ->
        reject(
          conn,
          :invalid_params,
          "Missing required #{Protocol.meta_client_capabilities_key()} in params._meta."
        )

      _other ->
        reject(
          conn,
          :invalid_params,
          "#{Protocol.meta_client_capabilities_key()} must be an object."
        )
    end
  end

  # `Mcp-Method` and `Mcp-Name` mirror body fields into headers so an
  # intermediary can route and authorize without parsing the body. They are only
  # safe to route on if they cannot disagree with the body, so a mismatch is
  # refused here the same way a version mismatch is.
  defp check_mirrored_headers(conn, body) do
    with :ok <- match_header(conn, Protocol.method_header(), body["method"], "Mcp-Method"),
         :ok <-
           match_header(conn, Protocol.name_header(), Protocol.named_subject(body), "Mcp-Name") do
      conn
    else
      {:error, message} -> reject(conn, :header_mismatch, message)
    end
  end

  # A method that names no subject sends no `Mcp-Name`, and must not be
  # required to.
  defp match_header(_conn, _header, nil, _label), do: :ok

  defp match_header(conn, header, expected, label) do
    case get_req_header(conn, header) do
      [] ->
        {:error, "Missing required #{label} header."}

      [raw | _] ->
        case Protocol.decode_header_value(raw) do
          {:ok, ^expected} -> :ok
          {:ok, other} -> {:error, "#{label} header (#{other}) does not match the request body."}
          :error -> {:error, "#{label} header is not valid Base64 sentinel encoding."}
        end
    end
  end

  # Every POST declares its protocol version twice: in `params._meta` and in the
  # `MCP-Protocol-Version` header. Both are required, and they must agree.
  #
  # The duplication is deliberate — a gateway can route and rate-limit on the
  # header without parsing the body, but only if the header cannot disagree with
  # what the server will actually execute. So a mismatch is refused outright
  # rather than resolved in favour of either side.
  defp check_declared_version(conn, body) do
    header = get_req_header(conn, Protocol.protocol_version_header()) |> List.first()
    meta = Protocol.declared_version(body)

    cond do
      is_nil(header) ->
        reject(conn, :header_mismatch, "Missing required MCP-Protocol-Version header.")

      is_nil(meta) ->
        reject(
          conn,
          :header_mismatch,
          "Missing required #{Protocol.meta_protocol_version_key()} in params._meta."
        )

      header != meta ->
        reject(
          conn,
          :header_mismatch,
          "MCP-Protocol-Version header (#{header}) does not match " <>
            "#{Protocol.meta_protocol_version_key()} (#{meta})."
        )

      not Protocol.supported?(header) ->
        reject(
          conn,
          :unsupported_protocol_version,
          "Unsupported protocol version #{header}. Supported: " <>
            Enum.join(Protocol.supported(), ", ") <> "."
        )

      true ->
        conn
    end
  end

  defp reject(conn, code, message), do: Emissary.Web.MCPError.halt(conn, 400, code, message)
end
