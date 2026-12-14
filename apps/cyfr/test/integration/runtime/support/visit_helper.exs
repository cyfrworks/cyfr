# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Visit do
  @moduledoc """
  A visit as a runtime test starts one, the way `Opus.Tincture` admits it:
  the owner's tincture `t:local.<name>` whose one static dependency is the
  reagent `app`, the owner's share of it with everyone, and the visitor's
  frame of it naming that share. `open!/4` answers the tincture's
  reference and the share use `Opus.run_root_edge/5` takes, whose visitor
  the run's row names as the person it runs for.
  """

  @version "1.0.0"

  @doc """
  The tincture `name` of `owner` over `app` (`r:local.<name>`), shared,
  and `visitor`'s frame of it: `{tincture_ref, share_use}`.
  """
  @spec open!(Sanctum.Context.t(), Sanctum.Context.t(), String.t(), String.t()) ::
          {String.t(), map()}
  def open!(owner, visitor, name, app) do
    unit = Prima.EntryPath.version_dir("t", "local", name, @version)

    Arca.Test.UnitFixtures.lay_unit!(owner, unit, [
      {"cyfr-manifest.json",
       Jason.encode!(%{
         "tincture" => %{"entry" => "index.html"},
         "dependencies" => %{"static" => [app]}
       })},
      {"index.html", "<html></html>"}
    ])

    {:ok, _} = Compendium.Registry.register_from_arca(owner, unit)

    {:ok, share} =
      Sanctum.TestContext.confirming(
        owner,
        &Sanctum.Shares.create(&1, %{tincture: "t:local.#{name}", audience: "everyone"})
      )

    {:ok, entry} = Sanctum.Consent.Entries.get_entry(owner, name, @version, "local", "t")

    {:ok, frame} =
      Arca.FrameCredentials.mint(Sanctum.Context.actor(visitor), %{
        user_id: visitor.user_id,
        publisher: "local",
        name: name,
        version: @version,
        version_digest: entry.release_digest,
        frame_id: "frm_#{System.unique_integer([:positive])}",
        source_kind: "session",
        source_id: "c2Vzc2lvbg",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second),
        share_id: share.id
      })

    {"t:local.#{name}:#{@version}",
     %{
       share_id: share.id,
       user_id: visitor.user_id,
       admitted: %{audience: share.audience, thread_id: share.thread_id},
       credential_id: frame.id
     }}
  end
end
