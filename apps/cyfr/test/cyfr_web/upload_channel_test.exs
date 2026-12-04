# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.UploadChannelTest do
  @moduledoc """
  The console socket's upload channel (`CyfrWeb.UploadChannel`) with two
  CYFRs open in one BEAM (`Cyfr.Test.Instances`): a real upload through
  the console's own socket, joined, written, consumed and cancelled, and
  ended with the LiveView it uploads to; and an upload token one CYFR's
  page signed, which joins nothing on the other's socket and registers
  nothing with the page, nor once that page has ended.

  The uploading LiveView is this test's, mounted as every console view
  is (`CyfrWeb.ContextGuard`'s `:instance`), at the CYFR its conn was
  admitted for; its upload's channel is reached through
  `CyfrWeb.LiveSocket`'s routes, as a browser's is.
  """

  use ExUnit.Case, async: false

  import Phoenix.ChannelTest
  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest

  alias Cyfr.Test.Instances

  @endpoint CyfrWeb.Endpoint

  @moduletag :capture_log

  defmodule Uploader do
    @moduledoc false
    use Phoenix.LiveView

    on_mount {CyfrWeb.ContextGuard, :instance}

    @impl true
    def mount(_params, _session, socket) do
      {:ok,
       socket
       |> assign(:consumed, [])
       |> allow_upload(:file, accept: :any, max_entries: 1, chunk_size: 4)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <form id="up" phx-change="validate" phx-submit="save">
        <.live_file_input upload={@uploads.file} />
      </form>
      <p :for={entry <- @uploads.file.entries} id={"entry-" <> entry.ref}>{entry.progress}</p>
      <p :for={body <- @consumed} class="consumed">{body}</p>
      """
    end

    @impl true
    def handle_event("validate", _params, socket), do: {:noreply, socket}

    def handle_event("save", _params, socket) do
      bodies =
        consume_uploaded_entries(socket, :file, fn %{path: path}, _entry ->
          {:ok, File.read!(path)}
        end)

      {:noreply, assign(socket, :consumed, bodies)}
    end

    def handle_event("cancel", %{"ref" => ref}, socket),
      do: {:noreply, cancel_upload(socket, :file, ref)}
  end

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup %{b: b} do
    Instances.route_hosts!()
    %{a: Instances.a(), b: b}
  end

  # The socket a browser at `side`'s host connects, through the proxy
  # listener's route: its process is this test's.
  defp socket!(side) do
    {:ok, socket} =
      connect(CyfrWeb.LiveSocket, %{},
        connect_info: %{
          peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
          x_headers: [{"x-cyfr-ingress", "proxy"}],
          uri: URI.parse("https://#{Instances.host(side)}/live/websocket")
        }
      )

    socket
  end

  # The uploading view, mounted at `instance`, as its page rendered there.
  defp uploader!(instance) do
    {:ok, view, _html} =
      build_conn()
      |> CyfrWeb.Ingress.put_instance(instance)
      |> live_isolated(Uploader, session: CyfrWeb.ContextGuard.view_session(instance))

    view
  end

  defp file(view, side) do
    Phoenix.LiveViewTest.__file_input__(
      view,
      "#up",
      :file,
      [%{name: "notes.txt", content: "kept at A", type: "text/plain"}],
      fn -> {:ok, socket!(side)} end
    )
  end

  # The token LiveView hands the browser for the upload's one entry.
  defp token!(upload) do
    {:ok, %{entries: entries}} = preflight_upload(upload)
    [token] = Map.values(entries)
    token
  end

  describe "an upload at A, through the console's socket" do
    test "is joined, written and consumed", %{a: a} do
      view = uploader!(a)
      upload = file(view, :a)

      assert render_upload(upload, "notes.txt") =~ "100"
      assert view |> form("#up") |> render_submit() =~ ~s(<p class="consumed">kept at A</p>)
    end

    test "is cancelled half-way, and its entry is gone", %{a: a} do
      view = uploader!(a)
      upload = file(view, :a)
      [%{"ref" => ref}] = upload.entries

      assert render_upload(upload, "notes.txt", 50) =~ "50"
      assert has_element?(view, "#entry-#{ref}")

      # The click's own render still holds the cancelled entry: the page
      # drops it when it hears that the entry's channel has ended, so the
      # test asks once that channel has gone.
      %{"notes.txt" => channel} = Phoenix.LiveViewTest.UploadClient.channel_pids(upload)
      ended = Process.monitor(channel)

      render_click(view, "cancel", %{"ref" => ref})
      assert_receive {:DOWN, ^ended, :process, ^channel, _reason}, 5_000
      refute has_element?(view, "#entry-#{ref}")
    end

    test "ends with the LiveView it uploads to", %{a: a} do
      view = uploader!(a)
      token = view |> file(:a) |> token!()

      {:ok, _reply, channel} = subscribe_and_join(socket!(:a), "lvu:1", %{"token" => token})
      ref = Process.monitor(channel.channel_pid)
      Process.unlink(channel.channel_pid)

      die!(view)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
    end
  end

  # The LiveView's death: the test client links the test to it, so the
  # test lets the exit through as a message.
  defp die!(view) do
    Process.flag(:trap_exit, true)
    Process.exit(view.pid, :kill)
  end

  describe "a token A's page signed" do
    test "joins nothing on B's socket, and registers nothing with A's page", %{a: a} do
      view = uploader!(a)
      token = view |> file(:a) |> token!()

      assert {:error, %{reason: :invalid_token}} =
               subscribe_and_join(socket!(:b), "lvu:1", %{"token" => token})

      # Nothing was registered with A's page: its own socket's join is the
      # first, which LiveView refuses for an entry already registered.
      assert {:ok, _reply, _channel} =
               subscribe_and_join(socket!(:a), "lvu:1", %{"token" => token})
    end

    test "joins nothing once the page has ended", %{a: a} do
      view = uploader!(a)
      token = view |> file(:a) |> token!()

      ref = Process.monitor(view.pid)
      die!(view)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000

      assert {:error, %{reason: :invalid_token}} =
               subscribe_and_join(socket!(:a), "lvu:1", %{"token" => token})
    end
  end
end
