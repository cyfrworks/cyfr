# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Visit do
  @moduledoc """
  A visit's use of its share, as a test admits a visit's root with it.

  `open!/4` is a visit as a runtime test starts one, the way
  `Opus.Tincture` admits it: the owner's tincture `t:local.<name>` whose
  one static dependency is the reagent `app`, the owner's share of it with
  everyone, and the visitor's frame of it naming that share. It answers
  the tincture's reference and the share use `Opus.run_root_edge/5` takes.
  `use!/2` is a use alone, for a fixture that admits a visit's root below
  the entries (`Arca.Test.Shares.use!/3`). Either way the store verifies
  the use and names its visitor on the root's row as the person the run
  is for.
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

  @doc """
  A use of a share of `owner`'s athanor by the person `visitor_id`, from a
  live frame credential in the visitor's own athanor.
  """
  @spec use!(Sanctum.Context.t(), String.t()) :: map()
  def use!(%Sanctum.Context{} = owner, visitor_id) when is_binary(visitor_id) do
    visitor =
      Prima.Actor.in_athanor(owner.instance, Sanctum.Test.People.athanor!(visitor_id).id)

    Arca.Test.Shares.use!(Sanctum.Context.actor(owner), visitor, visitor_id)
  end
end
