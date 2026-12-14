# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP do
  @moduledoc """
  MCP (Model Context Protocol) implementation for CYFR.

  This module is the main entry point for MCP protocol handling.
  It coordinates message decoding and request routing.

  ## Protocol Support

  Implements MCP #{Prima.MCP.Protocol.version()} with:
  - JSON-RPC 2.0 message format, one message per request — never a batch
  - Streamable HTTP transport, POST only
  - Per-request protocol version and client capabilities in `params._meta`;
    there is no handshake and no session
  - Tool discovery and execution

  ## Usage

      # Handle an incoming MCP message
      {:ok, result, id} = Emissary.MCP.handle_message(ctx, json_message)

  """

  alias Emissary.MCP.Router
  alias Prima.MCP.Message
  alias Sanctum.Context

  @doc """
  Handle an incoming MCP JSON-RPC message.

  Takes the caller's `%Sanctum.Context{}` and the decoded JSON body. Returns
  `{:ok, result, id}`, `:ok` for a notification, or
  `{:error, code, message, data, id}` (`refusal_error/2`), whose `id` is
  `nil` for a message that could not be read as one.

  There is no list-of-messages clause. The specification requires the POST body
  to be a single request or notification, and `Emissary.Web.MCPController`
  rejects a batch before it reaches here.
  """
  def handle_message(%Context{} = ctx, params) when is_map(params) do
    with {:ok, message} <- Message.decode(params) do
      handle_decoded(ctx, message)
    else
      {:error, reason, sentence} ->
        {code, sentence, data} = refusal_error(reason, message: sentence)
        {:error, code, sentence, data, nil}
    end
  end

  @doc """
  The JSON-RPC error `/mcp` answers a refusal with, `{code, message,
  data}`: the one way every error on `/mcp` is built, so none leaves
  without its class.

  `reason` is the refusal, a reason term or a `%Prima.Refusal{}`,
  classified by `Sanctum.Refusals.classify/2`. The code is the one
  `Prima.MCP.Message.refusal_code/3` picks for the method it answers, the
  data its class (`Prima.MCP.Message.refusal_data/1`). Options:

    * `:where` — the method answered, `:tools_call`, `:resources_read`
      or `:transport` (the default);
    * `:auth_method` — the caller's credential, which chooses an
      authorization refusal's sentence;
    * `:message` — a sentence naming what the request said, in place of
      the refusal's own.
  """
  @spec refusal_error(term(), keyword()) :: {atom(), String.t(), map()}
  def refusal_error(reason, opts \\ []) do
    refusal = Sanctum.Refusals.classify(reason, Keyword.get(opts, :auth_method))
    where = Keyword.get(opts, :where, :transport)
    code = Message.refusal_code(refusal, where, Sanctum.Refusals.code_override(refusal))

    {code, Keyword.get(opts, :message) || refusal.message, Message.refusal_data(refusal)}
  end

  defp handle_decoded(ctx, %Message{type: :request, id: id} = message) do
    case Router.dispatch(ctx, message) do
      {:ok, result} -> {:ok, result, id}
      {:error, code, msg, data} -> {:error, code, msg, data, id}
    end
  end

  defp handle_decoded(ctx, %Message{type: :notification} = message) do
    Router.dispatch(ctx, message)
  end

  defp handle_decoded(ctx, %Message{type: :response} = message) do
    Router.dispatch(ctx, message)
  end

  defp handle_decoded(ctx, %Message{type: :error} = message) do
    Router.dispatch(ctx, message)
  end
end
