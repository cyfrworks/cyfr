# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.MCP.Protocol do
  @moduledoc """
  The MCP protocol revision this server speaks, and the vocabulary that goes
  with it.

  Defines the protocol revision used for request validation and discovery.

  Everything that needs the version reads it here. The plugs still bind it to a
  module attribute because they match it in a pattern, which a function call
  cannot do; the attribute is initialized from `version/0` at compile time, so
  there is still one source.
  """

  @version "2026-07-28"

  @supported [@version]

  # Offered only outbound, to a peer that still requires the stateful
  # `initialize` handshake; never accepted inbound (`supported?/1`).
  @legacy_version "2025-03-26"

  # Reverse-DNS `_meta` keys defined by the specification. Every request carries
  # its own version, identity and capabilities here instead of establishing them
  # once in a handshake — that is what makes the protocol stateless.
  @meta_protocol_version "io.modelcontextprotocol/protocolVersion"
  @meta_client_info "io.modelcontextprotocol/clientInfo"
  @meta_client_capabilities "io.modelcontextprotocol/clientCapabilities"
  @meta_server_info "io.modelcontextprotocol/serverInfo"

  # CYFR's own `_meta` keys on a `tools/call` that names a pending
  # confirmation: the secret its `confirmation_required` signal answered,
  # which the call repeats under (`Emissary.Web.Plugs.MCPRequestMetadata`),
  # and `true` beside it to withdraw that request instead of repeating it.
  @meta_confirmation_id "cyfr/confirmationId"
  @meta_confirmation_withdraw "cyfr/confirmationWithdraw"

  # CYFR's own key for a refusal's class (`Prima.Refusal`), as its string:
  # in the `_meta` of a `tools/call` result its handler refused
  # (`isError: true`), and in the `data` of a JSON-RPC error that answers
  # a refusal (`Prima.MCP.Message.refusal_data/1`).
  @meta_refusal_class "cyfr/refusalClass"

  # CYFR's own key for the id of the run a failed `execution.run` started,
  # in the `_meta` of its result beside the class.
  @meta_execution_id "cyfr/executionId"

  # Every result declares its type so a client can tell a finished answer from
  # one that is asking for more input. `:input_required` is the multi-round-trip
  # half and has no producer yet; it is named here so the vocabulary is complete
  # and the encoder does not have to grow a second shape later.
  @result_types %{complete: "complete", input_required: "input_required"}

  # Read the server version from application metadata for result _meta.
  @server_name "CYFR"

  @doc "The `_meta` key carrying the protocol version of a request."
  @spec meta_protocol_version_key() :: String.t()
  def meta_protocol_version_key, do: @meta_protocol_version

  @doc "The `_meta` key carrying the calling client's identity."
  @spec meta_client_info_key() :: String.t()
  def meta_client_info_key, do: @meta_client_info

  @doc "The `_meta` key carrying the calling client's capabilities."
  @spec meta_client_capabilities_key() :: String.t()
  def meta_client_capabilities_key, do: @meta_client_capabilities

  @doc "The `_meta` key carrying the secret of the confirmation a `tools/call` names."
  @spec meta_confirmation_id_key() :: String.t()
  def meta_confirmation_id_key, do: @meta_confirmation_id

  @doc """
  The `_meta` key that, `true` beside `meta_confirmation_id_key/0`, makes a
  `tools/call` withdraw the request that secret names rather than repeat it.
  """
  @spec meta_confirmation_withdraw_key() :: String.t()
  def meta_confirmation_withdraw_key, do: @meta_confirmation_withdraw

  @doc """
  The key carrying a refusal's class: in a failed tool result's `_meta`,
  and in the `data` of a JSON-RPC error that answers a refusal.
  """
  @spec meta_refusal_class_key() :: String.t()
  def meta_refusal_class_key, do: @meta_refusal_class

  @doc "The key carrying the id of the run that broke, in a failed tool result's `_meta`."
  @spec meta_execution_id_key() :: String.t()
  def meta_execution_id_key, do: @meta_execution_id

  # Headers a conforming client sends on every request, lower-cased because
  # `Plug.Conn` down-cases and RFC 9110 makes field names case-insensitive.
  #
  # These names live here — with the list built FROM them — because three
  # parties must agree exactly: the CORS preflight advertises the list, the
  # metadata plug demands each header, and the outbound client sends them.
  # When any of those spelled a name for itself, the copies drifted and
  # locked every cross-origin client out.
  @protocol_version_header "mcp-protocol-version"
  @method_header "mcp-method"
  @name_header "mcp-name"
  @request_headers [@protocol_version_header, @method_header, @name_header]

  @doc "The header carrying the declared protocol version."
  @spec protocol_version_header() :: String.t()
  def protocol_version_header, do: @protocol_version_header

  @doc "The header mirroring the request body's method."
  @spec method_header() :: String.t()
  def method_header, do: @method_header

  @doc "The header mirroring the request's named subject (tool/resource)."
  @spec name_header() :: String.t()
  def name_header, do: @name_header

  # Headers a client must be able to read off the response. `x-request-id` is
  # CYFR's, not the specification's, but a client that cannot read it cannot
  # correlate a failure with a server log.
  @exposed_headers [@protocol_version_header, "x-request-id"]

  # `x-mcp-header` on a tool's input property asks a client to mirror that
  # argument into `Mcp-Param-{Name}`. CYFR's outbound client produces these
  # for an external server's tools that ask for them
  # (`Opus.ToolServers.Server`). CYFR's own tools ask for none, so its
  # server reads none and its preflight advertises none; a preflight cannot
  # advertise a prefix, so a tool that asked would have its header named
  # in the CORS allow-list one by one.
  @param_header_prefix "mcp-param-"

  @doc """
  Request headers required on every MCP request, lower-cased.

  `mcp-name` is required only for methods that name a subject (`named_subject/1`),
  but it appears here unconditionally: a preflight advertises what a request
  *may* carry, not what this particular request does.
  """
  @spec request_headers() :: [String.t()]
  def request_headers, do: @request_headers

  @doc "Response headers a client must be able to read."
  @spec exposed_headers() :: [String.t()]
  def exposed_headers, do: @exposed_headers

  @doc "Prefix for headers mirrored from tool arguments by `x-mcp-header`."
  @spec param_header_prefix() :: String.t()
  def param_header_prefix, do: @param_header_prefix

  @doc """
  Whether the lower-cased header `name` mirrors the request body: the
  protocol version, the method, the named subject or a tool argument
  (`Mcp-Param-*`). A client derives each from the body it sends, so no
  other source may set one: a peer refuses a header that disagrees with
  the body.
  """
  @spec body_mirror?(String.t()) :: boolean()
  def body_mirror?(name),
    do: name in @request_headers or String.starts_with?(name, @param_header_prefix)

  @doc "The `_meta` key carrying this server's identity."
  @spec meta_server_info_key() :: String.t()
  def meta_server_info_key, do: @meta_server_info

  @doc """
  The `resultType` string for a result kind.

  A client that does not recognise the value must treat the result as invalid,
  so this is deliberately a closed set rather than a free string.
  """
  @spec result_type(:complete | :input_required) :: String.t()
  def result_type(kind) when is_map_key(@result_types, kind), do: @result_types[kind]

  @doc "This server's name and version, for a result's `_meta`."
  @spec server_info() :: %{String.t() => String.t()}
  def server_info do
    %{"name" => @server_name, "version" => Prima.Version.current()}
  end

  @doc """
  The protocol version declared in a request's `params._meta`, or `nil`.
  """
  @spec declared_version(term()) :: String.t() | nil
  def declared_version(%{"params" => %{"_meta" => %{@meta_protocol_version => v}}})
      when is_binary(v),
      do: v

  def declared_version(_), do: nil

  @doc """
  Decode a header value that may carry the specification's Base64 sentinel.

  Tool names and resource URIs are only *recommended* to be header-safe, so a
  value outside visible ASCII travels as `=?base64?<encoded>?=`. Comparing a
  header to a body value without decoding first would reject every legitimate
  request that needed the encoding.

  Returns the value unchanged when it carries no sentinel, and `:error` when the
  sentinel is present but its payload is not valid Base64.
  """
  @spec decode_header_value(String.t()) :: {:ok, String.t()} | :error
  def decode_header_value("=?base64?" <> rest) do
    case String.split(rest, "?=", parts: 2) do
      [encoded, ""] -> Base.decode64(encoded)
      _ -> :error
    end
  end

  def decode_header_value(value) when is_binary(value), do: {:ok, value}

  @doc """
  Encode a header value, in the specification's Base64 sentinel when it
  cannot travel as a plain header: empty, carrying surrounding whitespace,
  outside visible ASCII, or itself starting with the sentinel.
  `decode_header_value/1` reads either form back to `value`.
  """
  @spec encode_header_value(String.t()) :: String.t()
  def encode_header_value(value) when is_binary(value) do
    safe? =
      value != "" and value == String.trim(value) and
        not String.starts_with?(value, "=?base64?") and
        String.to_charlist(value) |> Enum.all?(&(&1 >= 0x20 and &1 <= 0x7E))

    if safe?, do: value, else: "=?base64?" <> Base.encode64(value) <> "?="
  end

  @doc """
  The value a request's `Mcp-Name` header must carry, or `nil` when the method
  does not name a subject.

  `tools/call` and `prompts/get` use `params.name`; `resources/read` uses
  `params.uri`, as the specification's standard request headers list them.
  This server serves no `prompts/get`; its client sends one to a server's
  prompts (`Opus.ToolServers.Server`).
  """
  @spec named_subject(term()) :: String.t() | nil
  def named_subject(%{"method" => method, "params" => %{"name" => name}})
      when method in ["tools/call", "prompts/get"] and is_binary(name),
      do: name

  def named_subject(%{"method" => "resources/read", "params" => %{"uri" => uri}})
      when is_binary(uri),
      do: uri

  def named_subject(_), do: nil

  @doc """
  The revision this server implements and announces.
  """
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  The revision this server offers a peer that requires the legacy
  `initialize` handshake: an upstream MCP server or a stdio backend.
  It is never among `supported/0`.
  """
  @spec legacy_version() :: String.t()
  def legacy_version, do: @legacy_version

  @doc """
  Every revision this server accepts, newest first.

  Returned by `server/discover` and in the `data.supported` of an
  `UnsupportedProtocolVersion` error, so a client can retry with something
  mutually understood instead of guessing.
  """
  @spec supported() :: [String.t()]
  def supported, do: @supported

  @doc """
  Whether this server can serve a request declaring `version`.
  """
  @spec supported?(term()) :: boolean()
  def supported?(version) when is_binary(version), do: version in @supported
  def supported?(_), do: false
end
