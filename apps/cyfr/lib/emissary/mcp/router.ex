# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP.Router do
  @moduledoc """
  Routes MCP method calls to appropriate handlers.

  Handles:
  - Discovery (server/discover)
  - Tool methods (tools/list, tools/call)
  - Resource methods (resources/list, resources/templates/list, resources/read)
  - Subscriptions (subscriptions/listen, answered by the controller because its
    response is an open stream)

  ## Authorization Model

  The Router decides nothing; the gate authorizes, once, and records the
  call as one admission decision under the call id the request's context
  carries (`ctx.call_id`), or one it mints. A `tools/call`
  of a tool the table holds goes to `Sanctum.Gate.call_external/4` with the
  caller's arguments as sent, and the gate authorizes the declared action
  before it casts the remaining fields, so an unauthorized caller
  receives the access refusal rather than a schema-detail error. What the
  gate refused before any handler ran (`stage: :admission`) is answered
  as a JSON-RPC error by its class; what the tool itself answered is a
  failed tool result carrying its refusal's class in `_meta`
  (`Prima.MCP.Protocol.meta_refusal_class_key/0`), except an
  authentication or permission refusal or a pending confirmation, which
  keeps its JSON-RPC code wherever it was raised. Discovery reads the same annotations through
  `Sanctum.Visibility`. Handlers keep only the residual checks an
  annotation cannot express (tenant presence, ownership, definition
  authority, the domain's finer consent arms).

  Authentication itself happens earlier, in `CyfrWeb.Plugs.Authenticate`.

  ## Public Tool Actions

  The anonymous surface — which tool actions a caller with no credential may
  reach — is the set of actions annotated `auth: :anonymous`, read through
  `Sanctum.Visibility`, which also decides what such a caller may
  *see*. Discovery and invocation read one declaration, so discovery
  advertises no action that invocation refuses.

  ## Resource Methods

  `resources/list` and `resources/templates/list` are unauthenticated
  metadata. `resources/read` is an ordinary operation call:
  `Sanctum.Resources.resolve/1` names the operation that
  declares the URI's scheme, and the Router calls it once through
  `Sanctum.Gate.call_external/4` with the URI as its one argument —
  the same gate, plane, authentication, permission and runner a
  `tools/call` gets. The Router makes no authorization decision of its
  own; it renders the answer.

  ## Dispatch Flow

      Request → Router.dispatch/2 → Handler module → Response
  """

  require Logger

  alias Prima.MCP.{Message, Protocol}

  @server_capabilities %{
    # `listChanged: true` is a promise to actually push. It is true for tools
    # because the catalogue genuinely changes — registering, removing, enabling
    # or disabling an external MCP server changes which `server:tool` names
    # exist — and `subscriptions/listen` delivers that event. It stays false for
    # resources, whose list is a fixed set of providers with no change feed;
    # claiming otherwise would leave a client waiting for a notification that
    # cannot arrive, which reads as "nothing changed" rather than "nobody is
    # watching".
    "tools" => %{
      "listChanged" => true
    },
    "resources" => %{
      "listChanged" => false
    },
    # Optional protocol extensions this server speaks. Empty until one is
    # implemented — the field is declared so a client can read it uniformly
    # rather than distinguishing "no extensions" from "old server".
    "extensions" => %{}
  }

  # How long a client may treat a cacheable result as fresh, and who may hold it.
  #
  # The tool and resource catalogues change only when an entry is registered
  # or removed, so a few minutes of staleness costs a client one out-of-date
  # listing and saves the server a poll per turn. They are `private` rather than
  # `public` because `ToolVisibility` filters the list by the caller's
  # permissions — two callers legitimately see different tools, so a shared
  # cache would serve one caller's view to another.
  @catalogue_ttl_ms :timer.minutes(5)
  @catalogue_scope "private"

  # Discovery carries no per-caller data: same versions, same capabilities, same
  # identity for everyone, so an intermediary may share it.
  @discover_ttl_ms :timer.hours(1)
  @discover_scope "public"

  # Resource contents are read under the caller's context and can differ per
  # caller. Never shared, and short — a resource is a live read, not a catalogue.
  @resource_ttl_ms :timer.seconds(30)
  @resource_scope "private"

  @doc """
  Dispatch an MCP message to the appropriate handler.

  For requests, returns `{:ok, result}` or `{:error, code, message}`.
  For notifications, returns `:ok`.

  Whatever origin `ctx` arrives with, the request is dispatched as
  `programmatic` (`Prima.Origin`): MCP is a programmatic surface, and
  nothing a client sends names another.
  """
  def dispatch(ctx, %Message{type: :request} = msg) do
    dispatch_method(programmatic(ctx), msg.method, msg.params, msg.id)
  end

  def dispatch(ctx, %Message{type: :notification} = msg) do
    dispatch_notification(programmatic(ctx), msg.method, msg.params)
  end

  def dispatch(_ctx, %Message{type: :response}) do
    # MCP spec: client responses (e.g., to server-initiated sampling) return 202
    :ok
  end

  def dispatch(_ctx, %Message{type: :error}) do
    # MCP spec: client error responses return 202
    :ok
  end

  # This entry's origin, over whatever the context arrived with.
  defp programmatic(%Sanctum.Context{} = ctx), do: %{ctx | origin: :programmatic}

  # ============================================================================
  # Lifecycle Methods
  # ============================================================================

  # Discover versions and capabilities without creating a session.
  defp dispatch_method(_ctx, "server/discover", _params, _id) do
    {:ok,
     cacheable(
       %{
         "supportedVersions" => Protocol.supported(),
         "capabilities" => @server_capabilities,
         "instructions" =>
           "CYFR runs reagents, small programs each in a sealed sandbox. A run reaches what " <>
             "the manifest of the reagent it starts from declares, and asks its person at each " <>
             "guarded call. Call tools/list for the catalogue; `execution.run` calls a " <>
             "reagent's function, `entry.search` and `entry.inspect` describe what is installed."
       },
       @discover_ttl_ms,
       @discover_scope
     )}
  end

  # ============================================================================
  # Tool Methods
  # ============================================================================

  # The catalogue's tools narrowed to what this caller can use, then the
  # outside servers' tools it can call now: the names a call is admitted
  # for, no more and no fewer, each projected into MCP's Tool object once
  # narrowed.
  defp dispatch_method(ctx, "tools/list", params, _id) do
    Sanctum.Catalog.list_tools()
    |> Sanctum.Visibility.filter_for_context(ctx)
    |> Kernel.++(Sanctum.Visibility.external_tools(ctx))
    |> Enum.map(&Message.tool/1)
    |> paginate("tools", params)
  end

  defp dispatch_method(ctx, "tools/call", params, _id) do
    name = params["name"]
    arguments = Map.get(params, "arguments", %{})

    unless is_binary(name) do
      refused(
        ctx,
        :invalid_params,
        :invalid_params,
        "Missing required field: name",
        nil,
        arguments
      )
    else
      # Unknown tools are protocol errors per spec. A `server:tool` name is
      # an outside server's, which the catalogue does not hold: the gate
      # resolves it (the server, the tool, its `console` setting) as part
      # of its admission and refuses one no server answers.
      case Sanctum.Catalog.get_tool(name) do
        {:ok, _declared} ->
          call_tool(ctx, name, arguments, true)

        {:error, :not_found} ->
          if String.contains?(name, ":") do
            call_tool(ctx, name, arguments, false)
          else
            refused(
              ctx,
              :invalid_params,
              {:not_found, "tool", name},
              "Unknown tool: #{name}",
              name,
              arguments
            )
          end
      end
    end
  end

  # ============================================================================
  # Resource Methods
  # The lists are unauthenticated metadata; a read is admitted by the
  # declared operation's gate (`read_resource/2`).
  # ============================================================================

  defp dispatch_method(_ctx, "resources/list", params, _id) do
    resources = Sanctum.Resources.list_resources()
    paginate(resources, "resources", params)
  end

  defp dispatch_method(_ctx, "resources/templates/list", params, _id) do
    templates = Sanctum.Resources.list_resource_templates()
    paginate(templates, "resourceTemplates", params)
  end

  # Require a nonempty URI string; reject other values as invalid_params.
  defp dispatch_method(ctx, "resources/read", params, _id) do
    case params do
      %{"uri" => uri} when is_binary(uri) and uri != "" ->
        read_resource(ctx, uri)

      %{"uri" => _} ->
        refused(
          ctx,
          :invalid_params,
          :invalid_params,
          ~s(resources/read requires a non-empty string "uri"),
          nil,
          %{}
        )

      _ ->
        refused(
          ctx,
          :invalid_params,
          :invalid_params,
          ~s(resources/read requires a "uri" parameter),
          nil,
          %{}
        )
    end
  end

  # ============================================================================
  # Unknown Method
  # ============================================================================

  defp dispatch_method(ctx, method, _params, _id) do
    refused(
      ctx,
      :method_not_found,
      :method_not_found,
      "Unknown method: #{method}",
      nil,
      %{}
    )
  end

  # A refusal this router makes before the gate — a request that names
  # no tool, a tool or method the table does not know, a read that names
  # no resource — is the request's admission decision, recorded under its
  # call id (the pipeline's, or one minted here for a caller that arrived
  # with none) with the names the request said, and answered as the
  # protocol error it is: `code` is the wire's, `reason` the refusal's.
  defp refused(ctx, code, reason, message, tool, input) do
    record_refusal(ctx, reason, tool, input)
    {:error, code, message}
  end

  defp record_refusal(ctx, reason, tool, input) do
    input = if is_map(input) and not is_struct(input), do: input, else: %{}

    # Under the pipeline's call id, or one the decision mints for a caller
    # that arrived with none.
    decision =
      Sanctum.Decisions.refused(ctx, reason,
        call_id: ctx.call_id,
        plane: :external,
        tool: tool,
        action: input_action(input)
      )

    Sanctum.Decisions.open(ctx, decision, %{input: input})
  end

  defp input_action(%{"action" => action}) when is_binary(action), do: action
  defp input_action(_input), do: nil

  defp read_resource(ctx, uri) do
    read =
      with {:ok, tool, action} <- Sanctum.Resources.resolve(uri) do
        Sanctum.Gate.call_external(tool, ctx, %{"action" => action, "uri" => uri},
          runner: :supervised,
          call_id: ctx.call_id
        )
      else
        # A URI no declared operation reads: refused here, before the gate,
        # and answered below by its class like every other refusal.
        {:error, reason} = refused ->
          record_refusal(ctx, reason, nil, %{"uri" => uri})
          refused
      end

    case read do
      {:ok, content} ->
        mime_type = Map.get(content, :mimeType, Prima.MediaType.json())
        encoded = encode_content(content)

        # Per MCP spec: binary content uses "blob" field, text uses "text" field
        content_entry =
          if Prima.MediaType.binary_mime?(mime_type) do
            %{"uri" => uri, "mimeType" => mime_type, "blob" => encoded}
          else
            %{"uri" => uri, "mimeType" => mime_type, "text" => encoded}
          end

        {:ok, cacheable(%{"contents" => [content_entry]}, @resource_ttl_ms, @resource_scope)}

      # Each refusal answers by its class: an authorization refusal with
      # the auth codes, a store outage as unavailable, an absent resource
      # as the MCP resource error.
      {:error, reason} ->
        protocol_error(ctx, reason, :resources_read)
    end
  end

  defp call_tool(ctx, name, arguments, catalogued) do
    case Sanctum.Gate.call_external(name, ctx, arguments,
           runner: :supervised,
           call_id: ctx.call_id
         ) do
      {:ok, result} ->
        {:ok, call_result(name, result, catalogued)}

      {:error, reason} ->
        if protocol_refusal?(reason) do
          protocol_error(ctx, reason, :tools_call)
        else
          refusal = Sanctum.Refusals.classify(reason)

          {:ok,
           %{
             "content" => [%{"type" => "text", "text" => refusal.message}],
             "isError" => true,
             "_meta" => %{
               Protocol.meta_refusal_class_key() => Atom.to_string(refusal.class)
             }
           }}
        end
    end
  end

  # A catalogued tool's answer that encodes to a JSON object also answers
  # in structuredContent, whatever this caller's view of the tool shows, so
  # a client gets the typed value without re-parsing the text block, and a
  # tool whose view shows an output schema always does, as MCP requires.
  # "An object" is read from the encoded text, never the term: a struct
  # may encode to a string. An outside server's tool answers its text
  # alone. An answer JSON cannot hold, its encoding failing or raising,
  # carries the router's sentence and no structuredContent, so the
  # response still encodes: the call completed.
  defp call_result(name, result, catalogued) do
    case Prima.Json.encode(result) do
      {:ok, encoded} ->
        call_result = %{
          "content" => [%{"type" => "text", "text" => encoded}],
          "isError" => false
        }

        if catalogued and String.starts_with?(encoded, "{"),
          do: Map.put(call_result, "structuredContent", result),
          else: call_result

      {:error, :unencodable} ->
        Logger.error("[MCP.Router] Tool #{name} returned non-JSON-encodable result")

        %{
          "content" => [
            %{"type" => "text", "text" => ~s({"error":"Tool returned non-serializable result"})}
          ],
          "isError" => false
        }
    end
  end

  # Which refusals are protocol errors rather than a failed tool result:
  # everything the gate refused before the tool ran — the caller's
  # authorization, the arguments, the action — answered by its class; and,
  # raised or returned by the tool itself, an authorization refusal
  # (`Sanctum.Unauthorized`) or a change that waits for its fresh
  # confirmation (`Prima.ConsentSignal`), which a client branches on
  # (`-33004`, and `-33505` for the confirmation) where an isError text
  # block gives it nothing to branch on.
  defp protocol_refusal?(%Prima.Refusal{stage: :admission}), do: true
  defp protocol_refusal?(%Prima.Refusal{reason: reason}), do: protocol_refusal?(reason)

  defp protocol_refusal?(reason),
    do: Sanctum.Unauthorized.reason?(reason) or Prima.ConsentSignal.signal?(reason)

  # A refusal answered as a JSON-RPC error: the code its class (or its
  # row's override, or the confirmation signal's tag) answers with, and its
  # sentence as `Sanctum.Refusals.classify/2` chooses it for the caller's
  # credential — a pending confirmation's with its `error.data`.
  defp protocol_error(ctx, reason, where) do
    refusal = Sanctum.Refusals.classify(reason, ctx.auth_method)
    code = Message.refusal_code(refusal, where, Sanctum.Refusals.code_override(refusal))
    inner = refusal.reason

    if Prima.ConsentSignal.signal?(inner),
      do: {:error, code, refusal.message, Prima.ConsentSignal.data(inner)},
      else: {:error, code, refusal.message}
  end

  defp encode_content(%{content: content}) when is_binary(content), do: content

  defp encode_content(%{content: content}), do: Prima.Json.safe_encode(content)
  defp encode_content(content) when is_map(content), do: Prima.Json.safe_encode(content)

  # ============================================================================
  # Notifications
  # ============================================================================

  # There is deliberately no `notifications/cancelled` clause. This revision
  # confines that notification to stdio — "on Streamable HTTP, closing the SSE
  # response stream is itself the cancellation signal and no
  # `notifications/cancelled` message is expected" — and this server speaks
  # only Streamable HTTP. `Emissary.Web.MCPController` cancels on stream close;
  # accepting the notification as well would be a second, unspecified way in.
  defp dispatch_notification(_ctx, method, _params) do
    require Logger
    # `method` is unvalidated client input headed for structured logs —
    # bound it so a caller cannot inflate a log line at will.
    Logger.warning("[MCP] Unknown notification: #{String.slice(to_string(method), 0, 200)}")
    :ok
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  # Cacheable results require ttlMs and cacheScope. ttlMs controls reuse
  # duration; public scope permits serving the same answer to any caller.
  # Permission-filtered results must not use public scope.
  defp cacheable(result, ttl_ms, scope) when is_map(result) do
    result
    |> Map.put("ttlMs", ttl_ms)
    |> Map.put("cacheScope", scope)
  end

  @default_page_size 50
  # The largest offset a cursor may name. A listing this server answers is
  # far shorter, so a larger one is no cursor it issued.
  @max_cursor_offset 1_000_000

  # A cursor is one this server issued (`encode_cursor/1`): anything else
  # is refused `-32602`, as the specification asks of an invalid cursor,
  # never read as the first page.
  defp paginate(items, key, params) do
    case decode_cursor(if(is_map(params), do: params["cursor"])) do
      {:ok, offset} -> {:ok, page(items, key, offset)}
      :error -> {:error, :invalid_params, "Invalid cursor"}
    end
  end

  defp page(items, key, offset) do
    page = Enum.slice(items, offset, @default_page_size)
    next_offset = offset + length(page)

    result = %{key => page}

    result =
      if next_offset < length(items) do
        Map.put(result, "nextCursor", encode_cursor(next_offset))
      else
        result
      end

    # Every page carries its own hints; the specification treats each page as an
    # independently cacheable response with its own freshness clock, and requires
    # one scope across all pages of a list.
    cacheable(result, @catalogue_ttl_ms, @catalogue_scope)
  end

  defp decode_cursor(nil), do: {:ok, 0}

  defp decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         {offset, ""} when offset in 0..@max_cursor_offset <- Integer.parse(raw) do
      {:ok, offset}
    else
      _ -> :error
    end
  end

  defp decode_cursor(_cursor), do: :error

  defp encode_cursor(offset) do
    Base.url_encode64(Integer.to_string(offset), padding: false)
  end

  # `tools/list` takes `cursor` alone, as the specification defines it. A
  # running reagent discovers what it may call through the `tools` tool
  # (`Sanctum.Providers.System`), which answers the in-chain view of the
  # catalogue.
end
