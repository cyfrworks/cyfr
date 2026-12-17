# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.SafeRedirectTest do
  @moduledoc """
  Every login gate lands through this one helper: on the console root, or
  on an athanor's page a sign-in names, a path the server made, never
  configuration and never user input.
  """
  use CyfrWeb.ConnCase, async: true

  test "lands on the console root as an internal redirect", %{conn: conn} do
    conn = CyfrWeb.SafeRedirect.post_login(conn)

    assert redirected_to(conn) == "/"
  end

  test "lands on an athanor's page a sign-in names, and on the root for any other path" do
    for to <- ["/a/@ivy/workspace/sth_1", "/a/@ivy?shell=threads&ref=sth_1"] do
      assert redirected_to(CyfrWeb.SafeRedirect.post_login(build_conn(), to)) == to
    end

    for elsewhere <- [
          "https://elsewhere.test/",
          "//elsewhere.test",
          "/a//elsewhere.test",
          "/a/../x",
          "/settings",
          nil
        ] do
      assert redirected_to(CyfrWeb.SafeRedirect.post_login(build_conn(), elsewhere)) == "/",
             inspect(elsewhere)
    end
  end
end
