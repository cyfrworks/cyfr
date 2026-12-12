# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ShellAddress do
  @moduledoc """
  An address the shell page's hook hands `PrismWeb.ShellLive`
  (`switch_canvas` naming a thread), as a page that has taken every move of
  the shell's hands it: `seen` is the view's own count of its moves of the
  page (`moves`). A test of a stale address names its `seen` itself.
  """

  import Phoenix.LiveViewTest

  @doc "`params` handed to `view` as the address the page is at now."
  def address(view, params),
    do: render_hook(view, "switch_canvas", Map.put(params, "seen", moves(view)))

  @doc "The view's count of its moves of the page."
  def moves(view), do: :sys.get_state(view.pid).socket.assigns.moves
end
