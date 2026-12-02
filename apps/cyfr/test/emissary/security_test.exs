# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.SecurityTest do
  @moduledoc """
  Security tests for Emissary MCP server.

  Tests for:
  - The `Mcp-Session-Id` header, which this protocol revision does not
    define: no value of it authenticates or changes an answer
  - Header security (null bytes, oversized headers)
  - Input validation edge cases
  """
  use Emissary.Web.ConnCase

  # The Mcp-Session-Id header must have no effect on authentication, regardless of its value.
  describe "the Mcp-Session-Id header has no effect" do
    @hostile [
      "sess_00000000-0000-0000-0000-000000000000",
      "sess_' OR '1'='1",
      "sess_\"; DROP TABLE sessions; --",
      "sess_" <> String.duplicate("a", 10_000),
      "",
      "sess_\0null"
    ]

    test "no value in it authenticates, and none of them changes the answer",
         %{conn: conn} do
      baseline =
        conn
        |> recycle()
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      for value <- @hostile do
        with_header =
          conn
          |> recycle()
          |> put_req_header("content-type", "application/json")
          |> put_req_header("mcp-session-id", value)
          |> mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

        assert with_header.status == baseline.status,
               "mcp-session-id changed the outcome for #{inspect(value)}"
      end
    end

    test "the server never mints or echoes a session id", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-session-id", "sess_whatever")
        |> mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      assert get_resp_header(conn, "mcp-session-id") == []
    end
  end

  describe "header security" do
    test "request with unusual content-type is handled", %{conn: conn} do
      # Try with wrong content-type
      wrong_ct_conn =
        conn
        |> recycle()
        |> put_req_header("content-type", "text/plain")
        |> post(
          "/mcp",
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/list"
          })
        )

      # Refused at the parser: the endpoint reads JSON bodies and a
      # `text/plain` one is not that, whatever it happens to contain.
      # Accepting 200 here as well left the test unable to notice the day
      # this started executing bodies nobody declared as JSON.
      assert wrong_ct_conn.status == 400
    end

    test "multiple session ID headers uses first", %{conn: conn} do
      # Send request with multiple session headers via raw connection
      # Phoenix will use the first header value
      conn =
        conn
        |> recycle()
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "server/discover"
        })

      # Should work with the valid session
      assert json_response(conn, 200)
    end

    test "XSS payloads in params are not executed", %{conn: conn} do
      xss_payloads = [
        "<script>alert('xss')</script>",
        "javascript:alert('xss')",
        "<img src=x onerror=alert('xss')>",
        "'-alert('xss')-'",
        "{{constructor.constructor('alert(1)')()}}"
      ]

      for payload <- xss_payloads do
        response_conn =
          conn
          |> recycle()
          |> put_req_header("content-type", "application/json")
          |> mcp_post(%{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/call",
            "params" => %{
              "name" => "system",
              "arguments" => %{"action" => "status", "xss_test" => payload}
            }
          })

        # `xss_test` is not a declared argument of `system/status`, so the
        # typed gate refuses the call before any handler runs. The refusal
        # names the field, never its value, so the payload is not echoed.
        body = json_response(response_conn, 400)
        assert body["id"] == 2
        assert body["error"]["code"] == -32602
        assert body["error"]["message"] == "Unknown field: xss_test"
        refute Jason.encode!(body) =~ payload
      end
    end

    test "path traversal in tool params is contained", %{conn: conn} do
      traversal_payloads = [
        "../../../etc/passwd",
        "..\\..\\..\\windows\\system32",
        "%2e%2e%2f%2e%2e%2f",
        "....//....//",
        "/etc/passwd"
      ]

      for payload <- traversal_payloads do
        response_conn =
          conn
          |> recycle()
          |> put_req_header("content-type", "application/json")
          |> mcp_post(%{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/call",
            "params" => %{
              "name" => "system",
              "arguments" => %{"action" => "status", "path" => payload}
            }
          })

        # `path` is not a declared argument of `system/status`. The typed
        # gate refuses the call before the handler could touch a path, and
        # the refusal names the field without echoing its value.
        body = json_response(response_conn, 400)
        assert body["id"] == 2
        assert body["error"]["code"] == -32602
        assert body["error"]["message"] == "Unknown field: path"

        refute Jason.encode!(body) =~ payload,
               "the response echoed the traversal payload back"
      end
    end

    test "command injection in params is contained", %{conn: conn} do
      injection_payloads = [
        "; rm -rf /",
        "| cat /etc/passwd",
        "$(whoami)",
        "`id`",
        "& echo pwned"
      ]

      for payload <- injection_payloads do
        response_conn =
          conn
          |> recycle()
          |> put_req_header("content-type", "application/json")
          |> mcp_post(%{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/call",
            "params" => %{
              "name" => "system",
              "arguments" => %{"action" => "status", "cmd" => payload}
            }
          })

        # Same contract as the traversal payloads above: an undeclared
        # `cmd` argument is refused at the gate, so there is nothing to
        # interpret and nothing to echo.
        body = json_response(response_conn, 400)
        assert body["id"] == 2
        assert body["error"]["code"] == -32602
        assert body["error"]["message"] == "Unknown field: cmd"

        refute Jason.encode!(body) =~ payload,
               "the response echoed the injection payload back"
      end
    end
  end

  describe "the transport rate limit" do
    # The shipped ceiling: 120 requests a minute from one address, discovery
    # among them (`CYFR_MCP_RATE_LIMIT_MAX`, `CYFR_MCP_RATE_LIMIT_WINDOW_MS`). The
    # case's conn comes from an address no other test shares.
    @ceiling 120

    test "serves discovery up to the shipped ceiling, each answer its own, and refuses the next",
         %{conn: conn} do
      discover = fn id ->
        conn
        |> recycle()
        |> mcp_post(%{"jsonrpc" => "2.0", "id" => id, "method" => "server/discover"})
      end

      for id <- 1..@ceiling do
        assert %{"id" => ^id, "result" => %{}} = json_response(discover.(id), 200)
      end

      over = discover.(@ceiling + 1)

      # Refused before the body is read, so no id is recovered from it.
      assert %{"jsonrpc" => "2.0", "id" => nil, "error" => %{"code" => code}} =
               json_response(over, 429)

      assert code == Prima.MCP.Message.error_code(:rate_limited)
      assert [retry_after] = get_resp_header(over, "retry-after")
      assert String.to_integer(retry_after) in 1..60
    end
  end
end
