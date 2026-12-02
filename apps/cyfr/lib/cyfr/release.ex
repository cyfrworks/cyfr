# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Release do
  @moduledoc """
  Release tasks: the operator's hands on a CYFR's database when no server
  holds it. Each runs as

      bin/cyfr eval "Cyfr.Release.migrate()"

  where `eval` starts no application, and each starts none either: it
  reaches exactly the file it is given through `Arca.Instance.Offline`, on
  a repo of its own that it stops again.

  ## Which CYFRs

  A zero-arity task acts on every CYFR this machine holds: what the
  configured resolver's `held/0` answers (`Cyfr.Instances.Resolver`), read
  cold, through the module `:instance_resolver` names, since no
  application start has installed one. In the ordinary release that is
  the one CYFR its environment describes
  (`Cyfr.RuntimeConfig.instance_description/0`). Each task has an arity
  taking one description (`Cyfr.Instances.Description`) instead.

  ## The tasks

    * `holders/0`: who holds each file's lease now, read and taking none.
    * `migrate/0`: makes a fresh file. There is no upgrade path, so
      migrating is only creating: an existing file is checked by its
      opening and refused here.
    * `mark_restore/0`: declares a restore in each file.
    * `cipher_audit/0` and `rotate_cipher_keys/1`: the key labels sealed
      rows carry, and their re-encryption onto the keyring's primary.

  `mark_restore`, `cipher_audit` and `rotate_cipher_keys` hold the file
  while they run (`Arca.Instance.Offline.with_file/3`): a file a server
  holds refuses them, and a server does not start on a file they hold.
  Each write they make verifies their hold in its own transaction, so a
  task whose hold was taken over writes nothing more.
  A task that cannot act raises a sentence saying why and what to do, so
  `eval` exits non-zero; nothing it reports shows a secret.

  ## Key rotation

  Add the new key to `CYFR_CRYPTO_KEYRING` and make it `primary`, keeping
  the old label among the keys, with the server stopped. Read
  `cipher_audit/0` to see the spread, run `rotate_cipher_keys/0`, which
  re-encrypts every sealed row onto the primary key and passes over rows
  already there, and read the audit again: only once nothing is left on
  the old label is the old key safe to drop. Then start the server once
  with `CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT` set to the fingerprint
  its refusal names (`Cyfr.KeyringFingerprint`).
  """

  alias Arca.Instance.Offline
  alias Cyfr.Instances.Description

  @typedoc "One live holder of a file's lease, as `cyfr update` reads it."
  @type holder :: %{
          node: String.t(),
          owner: String.t(),
          generation: pos_integer(),
          release: String.t(),
          lease_until: String.t()
        }

  @doc """
  Every live holder of the files of the CYFRs this machine holds: a
  file's lease row while it stands on the database's clock, as
  `%{node, owner, generation, release, lease_until}` (`owner` the
  holder's activation, `lease_until` in ISO 8601). A file that does not
  exist has none. Nothing is written and no lease is taken.

  `cyfr update`, `cyfr backup` and `cyfr restore` read it before they copy
  anything and go on only on an empty list, as

      bin/cyfr eval 'IO.puts("CYFR_LIVE_SLOTS=" <> JSON.encode!(%{release: Prima.Version.current(), slots: Cyfr.Release.holders()}))'

  A store that cannot answer raises, never reading as an empty list.
  """
  @spec holders() :: [holder()]
  def holders do
    load_app()
    Enum.flat_map(held(), &holders/1)
  end

  @doc "`holders/0` of one CYFR."
  @spec holders(Description.t()) :: [holder()]
  def holders(%Description{} = description) do
    load_app()

    case Offline.holders(Description.target(description)) do
      {:ok, rows} -> Enum.map(rows, &holder/1)
      {:error, refusal} -> raise refused(description, refusal)
    end
  end

  defp holder(row) do
    %{
      node: row.node,
      owner: row.owner,
      generation: row.generation,
      release: row.release,
      lease_until: DateTime.to_iso8601(row.lease_until)
    }
  end

  @doc """
  Make each held CYFR's file, fresh: migrated, its schema and tenant
  roster checked and its id recorded (`Arca.Instance.Offline.create/2`).
  An existing file is refused: its opening checks it.
  """
  @spec migrate() :: :ok
  def migrate do
    load_app()
    Enum.each(held(), &migrate/1)
  end

  @doc "`migrate/0` of one CYFR."
  @spec migrate(Description.t()) :: :ok
  def migrate(%Description{} = description) do
    load_app()

    case Offline.create(Description.target(description), description.id) do
      :ok -> :ok
      {:error, refusal} -> raise refused(description, refusal)
    end
  end

  @doc """
  Declare a restore in each held CYFR's file: the marker `restore_pending`
  (`Arca.SecurityTransitions.mark_restore/2`), whose value is a new
  restore id; a marker already written is answered as it stands, so a
  second run declares the same restore. Each file's next opening consumes
  it before its gate opens (`ARCHITECTURE.md` §6.9). Answers the restore
  ids in `held/0`'s order, joined by commas: one id in the ordinary
  release. `cyfr restore` runs it with the whole stack stopped, once every
  part of the backup is back, as

      bin/cyfr eval 'IO.puts("CYFR_RESTORE_ID=" <> Cyfr.Release.mark_restore())'

  and an operator who put a backup back by hand runs the same before the
  first start. A missing file refuses before any file is marked, naming
  it; a file a server holds refuses.
  """
  @spec mark_restore() :: String.t()
  def mark_restore do
    load_app()

    case held() do
      [] ->
        raise "No CYFR is held on this machine, so no restore was declared."

      held ->
        # Every file is there before any is marked, so a missing one
        # declares nothing anywhere.
        # arca:bypass-ok=B — whether each file exists, before any repo opens one.
        case Enum.reject(held, &File.regular?(&1.database)) do
          [] -> Enum.map_join(held, ",", &mark_restore/1)
          [missing | _] -> raise refused(missing, :missing)
        end
    end
  end

  @doc "`mark_restore/0` of one CYFR, answering its restore id."
  @spec mark_restore(Description.t()) :: String.t()
  def mark_restore(%Description{} = description) do
    load_app()

    case on_file(description, fn instance, slot ->
           Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance), slot)
         end) do
      {:ok, restore_id} ->
        restore_id

      {:error, reason} ->
        raise "The restore of CYFR #{description.id} could not be declared " <>
                "(#{Prima.LoggerContext.shape(reason)}); nothing was declared."
    end
  end

  @doc """
  Report which key label every sealed value of each held CYFR is
  encrypted under, each sealed column of a row counted, without decrypting
  anything (`Sanctum.Cipher.Rotation.audit/1`), by CYFR id.

  Run it before a rotation to see the spread, and after one to confirm the
  old label is gone. A non-zero `unknown`, or an `on_other` label the
  keyring no longer carries, means the key is still load-bearing and must
  not be dropped.
  """
  @spec cipher_audit() :: %{Prima.Instance.id() => {:ok, map()}}
  def cipher_audit do
    load_app()
    Map.new(held(), &{&1.id, cipher_audit(&1)})
  end

  @doc "`cipher_audit/0` of one CYFR."
  @spec cipher_audit(Description.t()) :: {:ok, map()}
  def cipher_audit(%Description{} = description) do
    load_app()
    sealing!(description)
    on_file(description, fn instance, _slot -> Sanctum.Cipher.Rotation.audit(instance) end)
  end

  @doc """
  Re-encrypt every sealed row of each held CYFR onto its keyring's primary
  key (`Sanctum.Cipher.Rotation.reencrypt_all/3`), by CYFR id.

  `dry_run: true` reports what would change and writes nothing. The run is
  fail-closed and resumable: a row that cannot be decrypted aborts it rather
  than being skipped into permanent unreadability, and rows already on the
  primary are passed over, so re-running after fixing the cause is safe.
  """
  @spec rotate_cipher_keys(keyword()) :: %{
          Prima.Instance.id() => {:ok, map()} | {:error, {atom(), term(), term()}}
        }
  def rotate_cipher_keys(opts \\ []) when is_list(opts) do
    load_app()
    Map.new(held(), &{&1.id, rotate_cipher_keys(&1, opts)})
  end

  @doc "`rotate_cipher_keys/1` of one CYFR."
  @spec rotate_cipher_keys(Description.t(), keyword()) ::
          {:ok, map()} | {:error, {atom(), term(), term()}}
  def rotate_cipher_keys(%Description{} = description, opts) when is_list(opts) do
    load_app()
    sealing!(description)

    on_file(description, fn instance, slot ->
      Sanctum.Cipher.Rotation.reencrypt_all(instance, slot, opts)
    end)
  end

  # The file held for `fun` (`Arca.Instance.Offline.with_file/3`), its
  # answer, or the refusal as a sentence.
  defp on_file(description, fun) do
    case Offline.with_file(Description.target(description), description.id, fun) do
      {:ok, answer} -> answer
      {:error, refusal} -> raise refused(description, refusal)
    end
  end

  # The cipher seals with the keyring this release was configured with
  # (`Sanctum.Cipher.keyring!/0`), one for the BEAM: a CYFR whose own
  # keyring is another is refused rather than read under the wrong key.
  # The ordinary release describes its one CYFR with that same setting
  # (`Cyfr.RuntimeConfig.instance_description/0`), so only a description
  # passed by hand reaches the refusal.
  defp sealing!(%Description{keyring: %{ring: ring}} = description) do
    unless ring == Application.get_env(:sanctum, :crypto_keyring) do
      raise "CYFR #{description.id}'s keyring is not the one this release seals with " <>
              "(CYFR_CRYPTO_KEYRING). The ordinary release describes its CYFR with that " <>
              "setting, so this comes only from a description given another keyring, and " <>
              "these tasks seal with that setting alone: describe the CYFR with it. " <>
              "Nothing was read or changed."
    end

    :ok
  end

  defp refused(%Description{id: id, database: database}, refusal) do
    case refusal do
      :exists ->
        "CYFR #{id}'s database already exists at #{database}, so nothing was created: " <>
          "a file is made once, and its opening checks it."

      :missing ->
        "CYFR #{id}'s database is not at #{database}; nothing was changed. " <>
          "Put the file back where its settings name it, or make a new one with Cyfr.Release.migrate()."

      :unbuilt ->
        "The file at #{database} holds no CYFR yet: it was made and never built; " <>
          "nothing was changed. Start CYFR, whose opening builds an empty file, " <>
          "or remove the file."

      :held_elsewhere ->
        "CYFR #{id}'s database at #{database} is held by a running server; nothing was changed. " <>
          "Stop it ('cyfr down'), then run this again."

      :wrong_instance ->
        "The database at #{database} is not CYFR #{id}'s: it records another CYFR's id, or none; " <>
          "nothing was changed."

      :database_error ->
        "CYFR #{id}'s database at #{database} did not answer; nothing was changed. Run this again."

      {:half_made, _sentence} ->
        "The file at #{database} holds no CYFR: it holds only the record of its migrations, " <>
          "left when the making of the file stopped before it finished; nothing was changed. " <>
          "Remove it: the next start of CYFR makes the file afresh."

      {:not_released, _answer} ->
        "The task ran on CYFR #{id}'s database at #{database}, but its hold on the file " <>
          "could not be given up: the hold runs out by itself within 15 seconds, and a start " <>
          "of CYFR before then is refused once. Run this again after that: it answers what " <>
          "it did, and does nothing twice."

      {_kind, sentence} when is_binary(sentence) ->
        sentence <> " Nothing was changed."
    end
  end

  # What the configured resolver holds, read without starting the
  # application, so through the module `:instance_resolver` names and not
  # the port's installed term (`Cyfr.Instances.Resolver`).
  defp held, do: Application.fetch_env!(:cyfr, :instance_resolver).held()

  defp load_app do
    # A task runs in `bin/cyfr eval`, where no application start installs
    # the log filter, over keys and sealed rows: Logger first, so the filter
    # goes ahead of its translator, then the filter (`Prima.LogFilter`).
    {:ok, _started} = Application.ensure_all_started(:logger)
    :ok = Prima.LogFilter.install()

    # The repository is the `arca` application's and the key rotation is
    # the `sanctum` application's; both are loaded so their configuration
    # is readable without starting either.
    Application.ensure_loaded(:arca)
    Application.ensure_loaded(:sanctum)
    Application.ensure_all_started(:ssl)
  end
end
