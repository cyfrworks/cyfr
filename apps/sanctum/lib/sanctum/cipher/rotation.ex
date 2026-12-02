# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Cipher.Rotation do
  @moduledoc """
  Key-rotation / re-encryption tooling for `Sanctum.Cipher`.

  Operator-driven: a batched keyset walk that re-encrypts every at-rest credential
  blob onto the current keyring primary so a retired key can be safely
  dropped.

  ## Usage

  The operator runs it through the release with the server stopped, whose
  entry points install the log filter before anything here reads a key or
  a sealed row and hold the file while it runs, its repo bound
  (`Cyfr.Release.cipher_audit/0`, `Cyfr.Release.rotate_cipher_keys/1`):

      bin/cyfr eval "Cyfr.Release.cipher_audit() |> IO.inspect()"
      bin/cyfr eval "Cyfr.Release.rotate_cipher_keys(dry_run: true) |> IO.inspect()"
      bin/cyfr eval "Cyfr.Release.rotate_cipher_keys() |> IO.inspect()"

  It starts no application: it reads the rows on the repo its caller has
  bound for `instance`, and the keyring `instance`'s caller handed Sanctum
  for it (`Sanctum.open/2`), never another CYFR's, and
  writes each row under the slot its caller's hold on the file won
  (`Arca.CipherRotation.swap/6`), so a rotation whose hold was taken over
  writes nothing more.

  ## Three-phase rotation

  1. Add the new key to `CYFR_CRYPTO_KEYRING`, point `primary` at it, redeploy.
     The system keeps working with mixed labels (old keys still decrypt).
  2. `reencrypt_all/3`, with the server stopped — per row: skip only when the row is already on
     `primary` (idempotent, resumable). Otherwise decrypt with the embedded label and
     re-encrypt under `primary`, rebuilding the AAD from the row's own tenant
     columns. The update is an in-place compare-and-swap on the exact old
     ciphertext, so a concurrent legitimate write is never clobbered. Any row
     that fails to decrypt aborts the run (fail closed) — a silently skipped
     row would become permanently undecryptable once the old key is dropped.
  3. `audit/1` — assert every row is on a key still in the keyring (and report
     anything not yet on `primary`) before the operator removes the old key.

  Vault entries rotate with everything else; tombstoned rows
  (`sealed_payload` erased) are excluded by query. Re-sealing never
  touches `payload_rev` — that column is the material CAS token, and a
  concurrent `vault.rotate` must not fail because an encryption pass
  rewrote unchanged material.

  ## Where the halves live

  The rows are `Arca.CipherRotation`'s: it holds the table roster, the
  keyset pages and the compare-and-set write, and it is asked as the
  CYFR's own system actor (`Prima.Actor.system/1`) because a rotation retires a key across
  every athanor at once. Nothing below this module sees a key or a
  plaintext — `classify/3` decrypts and re-seals in this process and hands
  ciphertext down.

  ## AAD reconstruction (must mirror the callers)

  The cipher binds the row's canonical tenant tuple as AAD. This module
  rebuilds that tuple from each row's stored columns; the shapes here MUST
  stay identical to how `Sanctum.Vault`, `Sanctum.Webhook`,
  and `Sanctum.ProviderCredentials` persist them (the athanor id the storage
  layer persists is bound through unchanged). Every `Sanctum.CipherAAD`
  purpose has a `rotate_row/3` clause here — the roster test pins the two
  lists together.
  """

  require Logger

  alias Sanctum.Cipher

  @batch 500

  @type summary :: %{
          scanned: non_neg_integer(),
          rotated: non_neg_integer(),
          skipped: non_neg_integer()
        }

  @doc """
  Re-encrypt every credential blob onto the keyring primary, each row
  written under `slot`, the slot the caller's hold on the file won
  (`Arca.CipherRotation.swap/6`): once it no longer stands the run ends
  `{:error, {table, :not_owner, id}}` with that row unwritten.

  Options: `:dry_run` (default `false`) — report what would change, write
  nothing; `:batch_size` (default #{@batch}).

  Returns `{:ok, %{webhooks: summary, vault_entries: summary,
  registry_tokens: summary, oauth_provider_credentials: summary,
  dry_run: bool}}`
  or `{:error, {table, reason, sample_id}}` (the run aborted fail-closed;
  rerun after fixing the cause — already-rotated rows are skipped).
  """
  @spec reencrypt_all(Prima.Instance.t(), Arca.ControlPlane.slot() | :none, keyword()) ::
          {:ok, map()} | {:error, {atom(), term(), term()}}
  def reencrypt_all(instance, slot, opts) when is_list(opts) do
    dry = Keyword.get(opts, :dry_run, false)
    opts = Keyword.put(opts, :slot, slot)

    tables()
    |> Enum.reduce_while({:ok, %{dry_run: dry}}, fn table, {:ok, acc} ->
      case rotate_table(instance, table, opts) do
        {:ok, summary} -> {:cont, {:ok, Map.put(acc, table, summary)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, result} ->
        :telemetry.execute([:cyfr, :sanctum, :crypto_rotation, :run], %{count: 1}, result)
        {:ok, result}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Report the key-label distribution across all credential tables without
  decrypting. Returns `{:ok, %{table => %{total, on_primary, on_other:
  %{label => count}, unknown: count}}}`, counting sealed values: a row that
  seals several columns counts each, so a column a concurrent write left
  under the old key shows. `unknown > 0` or any `on_other` label not in the
  keyring means it is NOT yet safe to retire that key; `reencrypt_all/3`
  run again moves what it reports.
  """
  @spec audit(Prima.Instance.t()) :: {:ok, map()}
  def audit(instance) do
    primary = Cipher.primary_label(instance)

    {:ok, Map.new(tables(), fn table -> {table, audit_table(instance, table, primary)} end)}
  end

  # The one roster: every credential table with sealed rows. It lives
  # below, beside the schemas it names, and `rotate_row/3` must have a
  # clause for each of them — a table with no clause fails loudly on its
  # first row rather than being walked past.
  defp tables, do: Arca.CipherRotation.tables()

  defp actor(instance), do: Prima.Actor.system(instance)

  # ==========================================================================
  # Per-table rotation (keyset pagination by id — bounded memory, resumable)
  # ==========================================================================

  defp rotate_table(instance, table, opts) do
    batch = Keyword.get(opts, :batch_size, @batch)
    acc = %{scanned: 0, rotated: 0, skipped: 0}

    case page(instance, table, nil, batch, acc, opts) do
      {:ok, summary} ->
        :telemetry.execute([:cyfr, :sanctum, :crypto_rotation, :table], summary, %{table: table})
        {:ok, summary}

      {:error, _} = err ->
        err
    end
  end

  # One page at a time, resuming from the last id seen. A store that
  # cannot answer ends the run with the cursor it stopped at, so a rerun
  # picks up there instead of walking the table again.
  defp page(instance, table, cursor, batch, acc, opts) do
    case Arca.CipherRotation.page(actor(instance), table, cursor, batch) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, rows} ->
        case reduce_rows(instance, table, rows, acc, opts) do
          {:ok, acc2} ->
            last_id = rows |> List.last() |> Map.fetch!(:id)
            page(instance, table, last_id, batch, acc2, opts)

          {:error, _} = err ->
            err
        end

      {:error, reason} ->
        Logger.error("[Cipher.Rotation] #{table} store error: #{inspect(reason)}")
        {:error, {table, reason, cursor}}
    end
  end

  defp reduce_rows(instance, table, rows, acc, opts) do
    Enum.reduce_while(rows, {:ok, acc}, fn row, {:ok, a} ->
      case rotate_row(instance, table, row, opts) do
        {:ok, outcome} ->
          {:cont, {:ok, bump(a, outcome)}}

        {:error, reason} ->
          {:halt, {:error, {table, reason, row.id}}}
      end
    end)
  end

  defp bump(a, :skipped), do: %{a | scanned: a.scanned + 1, skipped: a.skipped + 1}
  defp bump(a, :rotated), do: %{a | scanned: a.scanned + 1, rotated: a.rotated + 1}

  # ==========================================================================
  # Per-row rotation
  # ==========================================================================

  defp rotate_row(instance, :webhooks, row, opts) do
    aad = Sanctum.CipherAAD.webhook_secret(row.athanor_id, row.name)

    rotate_columns(instance, :webhooks, row, aad, opts)
  end

  defp rotate_row(instance, :vault_entries, row, opts) do
    aad = Sanctum.CipherAAD.vault_entry(row.athanor_id, row.id, row.provider_hint)

    rotate_columns(instance, :vault_entries, row, aad, opts)
  end

  defp rotate_row(instance, :registry_tokens, row, opts) do
    aad = Sanctum.CipherAAD.registry_token(row.user_id, row.registry, row.namespace_slug)

    rotate_columns(instance, :registry_tokens, row, aad, opts)
  end

  defp rotate_row(instance, :oauth_provider_credentials, row, opts) do
    aad = Sanctum.CipherAAD.provider_credential(row.athanor_id, row.provider)

    rotate_columns(instance, :oauth_provider_credentials, row, aad, opts)
  end

  # Skip the row iff every ciphertext column is already on the primary label;
  # otherwise re-encrypt the lagging columns and commit them together with one
  # compare-and-swap keyed on the row's *current* primary-secret ciphertext.
  defp rotate_columns(instance, table, row, aad, opts) do
    primary = Cipher.primary_label(instance)

    case classify(instance, row.ciphertexts, aad, primary) do
      {:error, _} = err ->
        err

      :skip ->
        {:ok, :skipped}

      {:rotate, planned} ->
        if Keyword.get(opts, :dry_run, false) do
          emit(table, row.id, :would_rotate)
          {:ok, :rotated}
        else
          commit(instance, table, row, planned, Keyword.fetch!(opts, :slot))
        end
    end
  end

  # planned: %{col => new_ct} for columns that needed rotation. A column is
  # finished only when it is already sealed on the primary key. Keys and
  # plaintext stay in this function: what leaves it is a map of re-sealed
  # ciphertext under the row's one AAD.
  defp classify(instance, ciphertexts, aad, primary) do
    Enum.reduce_while(ciphertexts, :skip, fn {col, ct}, state ->
      case Cipher.label(ct) do
        {:ok, ^primary} ->
          {:cont, state}

        {:ok, _other_label} ->
          case Cipher.decrypt(instance, ct, aad) do
            {:ok, plain} ->
              # encrypt/2 returns {:ok, _} or raises on keyring misconfig
              # (correct loud fail-closed for an operator-run task — it never
              # returns {:error, _}).
              {:ok, new_ct} = Cipher.encrypt(instance, plain, aad)
              {:cont, merge_plan(state, col, new_ct)}

            {:error, reason} ->
              {:halt, {:error, {:decrypt_failed, col, reason}}}
          end

        :error ->
          {:halt, {:error, {:not_a_cipher_envelope, col}}}
      end
    end)
  end

  defp merge_plan(:skip, col, ct), do: {:rotate, %{col => ct}}
  defp merge_plan({:rotate, m}, col, ct), do: {:rotate, Map.put(m, col, ct)}

  # The compare-and-set token is the ciphertext this row's page read in the
  # table's CAS column, which `Arca.CipherRotation` puts at the head of
  # `ciphertexts`. A miss means a concurrent legitimate write changed the
  # row; it is counted as skipped and reported, never as rotated, and a
  # later pass confirms it.
  defp commit(instance, table, row, planned, slot) do
    [{_cas_column, cas} | _] = row.ciphertexts

    case Arca.CipherRotation.swap(actor(instance), table, row.id, cas, planned, slot) do
      {:ok, :swapped} ->
        emit(table, row.id, :rotated)
        {:ok, :rotated}

      {:ok, :stale} ->
        emit(table, row.id, :cas_miss)
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp emit(table, id, result) do
    :telemetry.execute([:cyfr, :sanctum, :crypto_rotation, :row], %{count: 1}, %{
      table: table,
      id: id,
      result: result
    })
  end

  # ==========================================================================
  # Audit
  # ==========================================================================

  defp audit_table(instance, table, primary) do
    tally(instance, table, nil, %{total: 0, on_primary: 0, on_other: %{}, unknown: 0}, primary)
  end

  # Paged by the same cursor the rotation uses: an operator report over a
  # credential table is still a walk of every athanor's rows, and reading
  # it in one statement would be an unbounded read.
  #
  # Deliberate default: the audit is a read-only operator report — a table
  # the store cannot answer renders as an errored section, nothing acts on it.
  defp tally(instance, table, cursor, acc, primary) do
    case Arca.CipherRotation.ciphertext_page(actor(instance), table, cursor, @batch) do
      {:ok, []} ->
        acc

      {:ok, rows} ->
        acc =
          for %{ciphertexts: ciphertexts} <- rows, {_column, ct} <- ciphertexts, reduce: acc do
            acc -> count_label(ct, acc, primary)
          end

        tally(instance, table, rows |> List.last() |> Map.fetch!(:id), acc, primary)

      {:error, reason} ->
        Logger.error("[Cipher.Rotation] #{table} audit store error: #{inspect(reason)}")
        %{error: :database_error}
    end
  end

  defp count_label(ct, acc, primary) do
    acc = %{acc | total: acc.total + 1}

    case Cipher.label(ct) do
      {:ok, ^primary} -> %{acc | on_primary: acc.on_primary + 1}
      {:ok, other} -> %{acc | on_other: Map.update(acc.on_other, other, 1, &(&1 + 1))}
      :error -> %{acc | unknown: acc.unknown + 1}
    end
  end
end
