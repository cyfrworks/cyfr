# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Compendium.ReleaseImmutabilityTest do
  # Publishing different bytes or a different manifest under an existing
  # version must fail without changing storage. Filesystem scanning is
  # exempt based on ingress, not publisher name.
  use ExUnit.Case, async: false

  alias Compendium.{ComponentPath, Registry}

  # Two distinct, both-valid artifacts: the test guest, and the same
  # component plus an empty "cyfr" custom section — different bytes, same
  # behaviour and the same WIT folder, exactly the shape a rebuild produces.
  @wasm_a Cyfr.Test.Guests.wasm(:reagent)
  @wasm_b @wasm_a <> <<0x00, 0x05, 0x04>> <> "cyfr"

  setup tags do
    test_path = Path.join(System.tmp_dir!(), "release_immutability_#{:rand.uniform(1_000_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    Cyfr.Test.Sandbox.setup!(tags)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(), test_path: test_path}
  end

  defp publish(ctx, opts) do
    Registry.publish_bytes(
      ctx,
      Keyword.get(opts, :bytes, @wasm_a),
      %{
        name: Keyword.fetch!(opts, :name),
        version: "1.0.0",
        publisher: Keyword.get(opts, :publisher),
        description: Keyword.get(opts, :description, "original"),
        manifest: Keyword.get(opts, :manifest)
      },
      allow_overwrite: Keyword.get(opts, :allow_overwrite, true),
      unit_files: wit_folder()
    )
  end

  # The guest's WIT folder as a publish's unit files, under `wit/`.
  defp wit_folder, do: Cyfr.Test.Guests.unit_files(:reagent)

  # A tincture `name` at 1.0.0 under `acme`, through the pull's publish,
  # which takes no `local` entry.
  defp publish_tincture(ctx, name) do
    manifest = Jason.encode!(%{"name" => name, "version" => "1.0.0", "tincture" => %{}})

    Registry.publish_tincture_archive(
      ctx,
      tincture_archive([{"index.html", "<p>#{name}</p>"}]),
      %{name: name, version: "1.0.0", publisher: "acme", manifest: manifest},
      allow_overwrite: true
    )
  end

  # A gzipped tar of `{path, content}` entries, written through a scratch
  # file: `:erl_tar`'s in-memory create is unreliable on OTP 28.
  defp tincture_archive(files) do
    tar =
      Path.join(
        System.tmp_dir!(),
        "release_immutability_#{System.unique_integer([:positive])}.tar"
      )

    entries = for {path, content} <- files, do: {String.to_charlist(path), content}
    :ok = :erl_tar.create(String.to_charlist(tar), entries)
    bytes = File.read!(tar)
    File.rm!(tar)
    :zlib.gzip(bytes)
  end

  # ============================================================================
  # publish_bytes
  # ============================================================================

  describe "publish_bytes" do
    test "refuses a republish with different bytes", %{ctx: ctx} do
      {:ok, _} = publish(ctx, name: "immutable-bytes")

      assert {:error, {:release_immutable, details}} =
               publish(ctx, name: "immutable-bytes", bytes: @wasm_b)

      assert details.name == "immutable-bytes"
      assert details.version == "1.0.0"
      assert details.kind == "r"
      assert details.publisher == "local"
    end

    test "refuses a republish with a different manifest at identical bytes", %{ctx: ctx} do
      manifest = Jason.encode!(%{"caps" => %{"egress" => %{"domains" => ["a.example"]}}})
      widened = Jason.encode!(%{"caps" => %{"egress" => %{"domains" => ["*"]}}})

      {:ok, _} = publish(ctx, name: "immutable-manifest", manifest: manifest)

      assert {:error, {:release_immutable, _}} =
               publish(ctx, name: "immutable-manifest", manifest: widened)
    end

    test "an identical republish proceeds and refreshes metadata", %{ctx: ctx} do
      manifest = Jason.encode!(%{"caps" => %{"tools" => ["execution.run"]}})

      {:ok, first} = publish(ctx, name: "idempotent", manifest: manifest)

      assert {:ok, second} =
               publish(ctx, name: "idempotent", manifest: manifest, description: "refreshed")

      assert second.digest == first.digest
      assert second.release_digest == first.release_digest
      assert second.description == "refreshed"
    end

    test "a refused republish writes no bytes", %{ctx: ctx} do
      {:ok, _} = publish(ctx, name: "no-orphans")

      wasm_path = ComponentPath.wasm_path("local", "no-orphans", "1.0.0")

      {:ok, stored_before} = Arca.get(Sanctum.Context.actor(ctx), wasm_path)

      assert {:error, {:release_immutable, _}} =
               publish(ctx, name: "no-orphans", bytes: @wasm_b)

      # The artifact on disk is still the original — a refused publish must
      # not leave new bytes for the scanner to index.
      assert {:ok, ^stored_before} = Arca.get(Sanctum.Context.actor(ctx), wasm_path)

      {:ok, row} =
        Arca.ComponentStorage.get_component(
          Sanctum.Context.actor(ctx),
          "no-orphans",
          "1.0.0",
          "local",
          "r"
        )

      assert row.digest == Prima.Digest.sha256(@wasm_a)
    end

    test "different versions of the same reagent are unaffected", %{ctx: ctx} do
      {:ok, _} = publish(ctx, name: "versioned")

      assert {:ok, _} =
               Registry.publish_bytes(
                 ctx,
                 @wasm_b,
                 %{name: "versioned", version: "1.0.1"},
                 allow_overwrite: true,
                 unit_files: wit_folder()
               )
    end
  end

  describe "an entry's kind" do
    test "a reagent and a tincture of one publisher, name and version are two releases",
         %{ctx: ctx} do
      {:ok, reagent} = publish(ctx, name: "twin", publisher: "acme")

      # Each publish is compared with its own kind's release alone: the
      # tincture's bytes and manifest are not the reagent's, and the
      # reagent's republish comes after the tincture's row.
      assert {:ok, tincture} = publish_tincture(ctx, "twin")
      assert {:ok, _} = publish(ctx, name: "twin", publisher: "acme")

      assert {:ok, %{kind: "r", digest: reagent_digest}} =
               Registry.get(ctx, "twin", "1.0.0", "acme", "r")

      assert {:ok, %{kind: "t", digest: tincture_digest}} =
               Registry.get(ctx, "twin", "1.0.0", "acme", "t")

      assert {reagent_digest, tincture_digest} == {reagent.digest, tincture.digest}
    end
  end

  # Filesystem scanner exemption

  describe "directory register exemption" do
    test "a local rebuild re-registers with new bytes at an unchanged version", %{ctx: ctx} do
      manifest = %{
        "name" => "rebuilt",
        "version" => "1.0.0",
        "description" => "local build"
      }

      segments = ComponentPath.version_dir("r", "local", "rebuilt", "1.0.0")
      wit = for {rel, bytes} <- wit_folder(), do: {Enum.join(rel, "/"), bytes}

      write_component = fn bytes ->
        Arca.Test.UnitFixtures.lay_unit!(
          ctx,
          segments,
          [
            {ComponentPath.wasm_name(), bytes},
            {ComponentPath.manifest_name(), Jason.encode!(manifest)}
          ] ++ wit
        )
      end

      write_component.(@wasm_a)
      assert {:ok, _} = Registry.register_from_arca(ctx, segments)

      # A rebuild changes bytes at the same version: the scanner path is
      # exempt by design, and the release simply takes a new identity.
      write_component.(@wasm_b)
      assert {:ok, registered} = Registry.register_from_arca(ctx, segments)
      refute registered == :unchanged

      {:ok, row} =
        Arca.ComponentStorage.get_component(
          Sanctum.Context.actor(ctx),
          "rebuilt",
          "1.0.0",
          "local",
          "r"
        )

      assert row.digest == Prima.Digest.sha256(@wasm_b)
      assert row.release_digest != nil
    end
  end
end
