# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellSetupGrantTest do
  @moduledoc """
  The desktop a person first reaches after the sign-in that follows their
  admission: the sign-in ran the fill's local half, so the shipped canvas
  holds its baseline consent and opens with no grant asked, however the
  registry half went.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Prism.Frames
  alias Sanctum.Tenancy.Athanors

  @seed Path.expand("../../../../../seed", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "shell_setup_grant_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    seed = Path.join(dir, "seed")
    canvas = Path.join([seed, "entries", "local", "t", "canvas"])
    File.mkdir_p!(Path.dirname(canvas))
    File.cp_r!(Path.join([@seed, "entries", "local", "t", "canvas"]), canvas)
    File.cp_r!(Path.join(@seed, "aqua"), Path.join(seed, "aqua"))

    # A shipped reagent whose required dependency only a registry serves,
    # and a registry nothing answers at: the registry half fails at its
    # closure step.
    foo = Path.join([seed, "entries", "local", "r", "foo", "1.0.0"])
    File.mkdir_p!(foo)
    File.write!(Path.join(foo, "reagent.wasm"), Cyfr.Test.Guests.wasm(:reagent))

    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
      path = Path.join([foo | segments])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end

    File.write!(
      Path.join(foo, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "foo",
        "version" => "1.0.0",
        "caps" => %{"egress" => %{"domains" => []}},
        "dependencies" => %{"static" => ["r:someone.elsewhere"]}
      })
    )

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(dir, "base")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:19")

    # The fill the sign-in starts runs in the background under the paths
    # above: it stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()
    :ok
  end

  test "a sign-in whose registry half failed lands on the shipped canvas with its grant, and no grant is asked",
       %{conn: conn} do
    # Admitted with an athanor of their own, not yet filled.
    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    assert athanor.provisioned_at == nil

    # The sign-in that follows an admission, and the registry half it
    # started in the background.
    assert {:ok, :failed} =
             Cyfr.Test.Fill.settled!(athanor.id, fn ->
               Sanctum.Provisioning.after_sign_in(Arca.Test.SuiteBoot.instance(), user.user_id)
             end)

    # The registry half failed where it pulls, and the athanor is not filled.
    {:ok, row} = Athanors.get(Arca.Test.SuiteBoot.instance(), athanor.id)
    assert row.provisioned_at == nil
    assert %{step: "closure"} = Athanors.provisioning_failure(row)

    # The shipped canvas's grant stands: the newest version the seed ships
    # opens under it.
    version = Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version

    ctx =
      Sanctum.Provisioning.person_ctx(Arca.Test.SuiteBoot.instance(), user.user_id, athanor.id)

    assert {:ok, %{profile: %{id: profile_id, kind: :owner}, revision: 1}} =
             Sanctum.Consent.TinctureGrant.fetch(ctx, "t:local.canvas:#{version}")

    # Minted by the fill, attributed to the person whose sign-in caused it.
    assert {:ok, %{granted_via: "bootstrap", granted_by: granted_by}, _refs} =
             Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile_id)

    assert granted_by == user.user_id

    conn = log_in_user(conn, user, athanor_id: athanor.id)
    {view, _html} = mount_desktop(conn)

    # The shipped canvas is decided, trialled first as a new version is,
    # and nothing asks for a grant.
    wait_until(
      fn ->
        render(view)

        case shell_frames(view) do
          [%{reference: %{name: "canvas", version: ^version}, state: :live} | _] -> true
          _deciding -> false
        end
      end,
      5_000,
      "the shipped canvas to open"
    )

    assert :sys.get_state(view.pid).socket.assigns.grant_prompts == %{}
    refute render(view) =~ ~s(data-kind="grant")
    refute Enum.any?(shell_frames(view), &(&1.state == :refused))

    Cyfr.Test.Sandbox.end_views()
  end

  defp shell_frames(view), do: Frames.list(:sys.get_state(view.pid).socket.assigns.frames)
end
