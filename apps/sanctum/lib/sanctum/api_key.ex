# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ApiKey do
  @moduledoc """
  API key management for CYFR.

  Provides an interface for creating, retrieving, and managing API keys.
  Keys are stored via `Arca.ApiKeyStorage` (through MCP boundary).
  The actual key value is never stored — only a SHA-256 hash for validation
  lookups and a 12-char prefix for redacted display.

  There is one kind of key, `cyfr_sk_`, acting as the person who made it
  in the athanor it was made in. What it may do is fixed when it is made
  and never changed: its permissions, ticked from a preset (`presets/0`),
  and optionally the named tools it may run (`tools`): each a reagent
  named without its version, or an outside server's tool by its
  `server:tool` name. Left without tools, it runs any tool its person
  granted. Both live in the stored `scope` list: a tool's name
  always holds a `:` and a permission never does, and a name outside the
  permission vocabulary never reaches the key's context
  (`context_from_metadata/3`), so only `admit_tool/2` reads the tools.

  ## Usage

      ctx = Sanctum.TestContext.local()

      {:ok, %{api_key: "cyfr_sk_...", name: "deploy"}} =
        Sanctum.ApiKey.create(ctx, %{name: "deploy", scope: ["execute"], tools: ["r:local.ship"]})

      {:ok, [%{name: "deploy", scope: ["execute"], tools: ["r:local.ship"]}]} =
        Sanctum.ApiKey.list(ctx)

      {:ok, %{name: "deploy", scope: [...]}} =
        Sanctum.ApiKey.validate(instance, "cyfr_sk_...", client_ip: "192.168.1.10")

  ## Storage

  Keys are stored via `Arca.ApiKeyStorage`.
  """

  require Logger

  alias Sanctum.Context

  # Each permission a key may hold, in the order a person reads them, by
  # what it lets the key do. The wildcard is none of them: no key holds
  # it. `Sanctum.Atoms` declares the vocabulary; a test holds the two
  # equal.
  @permissions [
    {"execute", "Run tools"},
    {"entry_read",
     "Read the metadata and files of reagents and tinctures, discover published ones and list the models Aqua can use"},
    {"storage_read", "Read files, runs and logs"},
    {"entry_manage", "Add, reset and delete reagents and tinctures"},
    {"storage_write", "Write files itself, while a reagent it runs asks you first"},
    {"admin", "Manage keys, webhooks, programs and MCP servers"},
    {"vault_read", "List OAuth clients"}
  ]
  @permission_names Enum.map(@permissions, &elem(&1, 0))

  # What each permission lets a key do, line by line in a person's words:
  # what a page lists before a key is made. Each line names the
  # operations it speaks for, so the words are held to the operations'
  # own gates: a test walks every provider's operations and fails when one
  # a key can call under a permission is spoken for by no line of that
  # permission, or a line names one that permission does not gate. A gate
  # is the permission an operation declares, or one its handling asks for
  # in code. An operation only a person signed in can call (`consent:
  # :interactive`) is no key's, and no line names one. `needs` names a
  # second permission that gates every operation the line names; an
  # operation two permissions gate is named under each, or on a line that
  # says the second. `check` names a file that asks for the permission in
  # code, where no operation declares it. Words only: nothing here decides
  # what a key may call.
  @with_runs "With “Read files, runs and logs” too: "
  @lets %{
    "execute" => [
      {"Run reagents, and list and follow their runs",
       ~w(execution.run execution.run_stream execution.status execution.list)},
      {@with_runs <>
         "read a run's log, stop a run, and run again a failed run that a schedule or a feed started",
       ~w(execution.logs execution.cancel execution.retry), needs: "storage_read"},
      {"Make, change, pause and delete schedules",
       ~w(schedule.create schedule.update schedule.get schedule.list schedule.pause
          schedule.resume schedule.re_resolve schedule.delete)},
      {"Start builds and read how they stand", ~w(build.compile build.status)},
      {"Write a canvas's page", ~w(canvas.write)},
      {"Set, press and remove feeds", ~w(feed.bind feed.press feed.remove)}
    ],
    "entry_read" => [
      {"Read the metadata and files of reagents and tinctures",
       ~w(entry.get_blob entry.read_resource)},
      {"Discover published ones", ~w(entry.discover)},
      {"List the models Aqua can use", [], check: "apps/cyfr/lib/aqua/models.ex"}
    ],
    "storage_read" => [
      {"Read files, and the source of reagents and tinctures",
       ~w(file.list file.read resource.read source.read source.tree source.grep)},
      {"Read runs, with their events and logs",
       ~w(record.get record.list record.payload execution.read_resource)},
      {"Read the logs of calls and of what was refused",
       ~w(call_log.list call_log.get call_log.stats call_log.correlate decision.list
          decision.get decision.correlate decision.list_global decision.get_global
          policy_log.list policy_log.get policy_log.correlate)},
      {"Read how long records are kept", ~w(retention.get)}
    ],
    "entry_manage" => [
      {"Add, reset and delete reagents and tinctures; publishing one takes you, signed in",
       ~w(entry.create entry.fork entry.pull entry.reset entry.delete entry.removal)}
    ],
    "storage_write" => [
      {"Write, move and delete files, Aqua's own instructions among them; a reagent it runs still asks you first",
       ~w(file.write file.move file.delete)},
      {"Change the source of reagents and tinctures", ~w(source.write source.edit source.delete)},
      {"Withdraw a file you offered", ~w(file.withdraw)},
      {"Set how long records are kept", ~w(retention.set)}
    ],
    "admin" => [
      {"Make, replace and revoke API keys, and read which keys there are, never a key itself",
       ~w(key.create key.rotate key.revoke key.list key.get)},
      {"Make, change and revoke webhooks, replace a webhook's secret, and read their settings, never a secret",
       ~w(webhook.create webhook.update webhook.revoke webhook.rotate webhook.list webhook.get)},
      {"Read, check, refresh, enable, disable and remove your saved programs and MCP servers, and restart a program; adding or changing one takes you, signed in",
       ~w(programs.get programs.test programs.refresh programs.enable programs.disable
          programs.delete programs.restart connections.get connections.test
          connections.refresh connections.enable connections.disable connections.delete)},
      {"Send a notice to a webhook it names", ~w(system.notify)},
      {"Run the cleanup of old records", ~w(retention.cleanup)},
      {@with_runs <> "read every stored file of yours, not only threads and data",
       ~w(resource.read), needs: "storage_read"}
    ],
    "vault_read" => [
      {"List the providers you set an OAuth app for, with who set each and when, never a secret",
       ~w(oauth.list)}
    ]
  }

  @run ["execute", "entry_read", "storage_read"]

  # The first is what a key made without permissions holds.
  @presets [
    {"Run tools and read their runs", @run},
    {"Build reagents and tinctures", @run ++ ["entry_manage", "storage_write"]},
    {"Manage keys, webhooks, programs and MCP servers", ["admin"]}
  ]

  # ============================================================================
  # Public API
  # ============================================================================

  @doc "The permissions a key may hold, each with what it lets the key do, in reading order."
  @spec permissions() :: [{String.t(), String.t()}]
  def permissions, do: @permissions

  @doc """
  What each permission lets a key do, line by line, in reading order:
  every permission of `permissions/0` with at least one line.
  """
  @spec lets() :: [{String.t(), [String.t()]}]
  def lets, do: for({name, lines} <- spoken(), do: {name, Enum.map(lines, & &1.line)})

  @doc """
  `lets/0` with what holds each line to the operations: the operations
  the line speaks for (`operations`, as `tool.action`), a second
  permission that gates them as well (`needs`, or nil), and a file that asks
  for the permission in code where no operation declares it (`check`, or
  nil).
  """
  @spec spoken() :: [
          {String.t(),
           [
             %{
               line: String.t(),
               operations: [String.t()],
               needs: String.t() | nil,
               check: String.t() | nil
             }
           ]}
        ]
  def spoken do
    for name <- @permission_names do
      {name, @lets |> Map.get(name, []) |> Enum.map(&spoken_line/1)}
    end
  end

  defp spoken_line({line, operations}), do: spoken_line({line, operations, []})

  defp spoken_line({line, operations, opts}),
    do: %{line: line, operations: operations, needs: opts[:needs], check: opts[:check]}

  @doc """
  The presets a person ticks a key's permissions from, each its name and
  its permissions; the first is what a key made without permissions holds.
  """
  @spec presets() :: [{String.t(), [String.t()]}]
  def presets, do: @presets

  @doc """
  Create a new API key: a credential that outlives the session that
  mints it, so its issuance is a sensitive change (`credential_issuance`),
  decided here.

  ## Options

  - `:name` - Required. Human-readable name for the key, text the
    confirmation shows (`Prima.Confirmation.Preview.max_text/0`, no
    control character); any other is `{:error, :invalid_name}`.
  - `:scope` - Its permissions (`permissions/0`); absent or empty, the
    first preset's. A name outside them is `{:error, {:unknown_permission, name}}`.
  - `:tools` - The tools it may run, each a reagent's reference without
    its version (`r:local.ship`); absent or empty, any tool its person
    granted. One that is not such a reference is
    `{:error, {:invalid_tool, name}}`; more than the confirmation shows
    whole is refused where it is asked (`Sanctum.Consent.Authz.confirm/3`).
  - `:ip_allowlist` - List of allowed IPs/CIDRs (e.g., ["192.168.1.0/24", "10.0.0.1"])
  """
  def create(ctx, opts, issuance \\ [])

  def create(%Context{} = ctx, %{name: name} = opts, issuance)
      when is_binary(name) and is_list(issuance) do
    # What the key may do is checked before a confirmation is asked: a
    # request that could make no key asks for none.
    with :ok <- tenant(ctx),
         :ok <- named(name),
         {:ok, scope_list} <- permissions_of(Map.get(opts, :scope)),
         {:ok, tools} <- tools_of(Map.get(opts, :tools)),
         {:ok, _addresses} <- encode_allowlist(Map.get(opts, :ip_allowlist)),
         :ok <-
           Sanctum.Consent.Authz.confirm(
             ctx,
             :credential_issuance,
             creation(opts, scope_list, tools)
           ),
         {:ok, expectation} <- Sanctum.Issuance.expectation(ctx, issuance) do
      create_key(ctx, name, scope_list, tools, Map.put(opts, :expectation, expectation))
    end
  end

  def create(_ctx, _opts, _issuance), do: {:error, "name is required"}

  @doc """
  The sensitive change `create/3` asks the person to confirm for `opts`
  (`t:Sanctum.Consent.Authz.change/0`): `key.create` with `opts` as its
  arguments, the key by name, and as details what the permissions it will
  hold let it do (`scope`, in `permissions/0`'s words) and, when it is
  narrowed to them, the tools it may run (`tools`) as the key will store
  them and the addresses it may be used from (`used_from`). `{:error, reason}` for options
  that make no key, as `create/3` refuses them.
  """
  @spec creation(map()) :: {:ok, map()} | {:error, term()}
  def creation(%{name: name} = opts) when is_binary(name) do
    with :ok <- named(name),
         {:ok, scope_list} <- permissions_of(Map.get(opts, :scope)),
         {:ok, tools} <- tools_of(Map.get(opts, :tools)),
         {:ok, _addresses} <- encode_allowlist(Map.get(opts, :ip_allowlist)),
         do: {:ok, creation(opts, scope_list, tools)}
  end

  defp creation(opts, scope_list, tools) do
    %{
      operation: "key.create",
      arguments: opts,
      resource: opts.name,
      details:
        Map.reject(
          %{
            "scope" => scope_words(scope_list),
            "tools" => tools,
            "used_from" => opts[:ip_allowlist] || []
          },
          &match?({_, []}, &1)
        )
    }
  end

  # What each permission lets the key do, as the person ticked it: the
  # confirmation shows the words, and its arguments bind the names.
  defp scope_words(scope_list),
    do: for({name, what} <- @permissions, name in scope_list, do: what)

  # The key's confirmation shows its name, so a name is text the
  # confirmation holds.
  defp named(name) do
    if Prima.Identity.Encoding.text?(name, Prima.Confirmation.Preview.max_text()),
      do: :ok,
      else: {:error, :invalid_name}
  end

  defp tenant(ctx) do
    case Context.tenant_ok(ctx) do
      {:error, :missing_tenant} -> {:error, :athanor_required}
      :ok -> :ok
    end
  end

  defp create_key(ctx, name, scope_list, tools, opts) do
    key = generate_key()
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    ip_allowlist = Map.get(opts, :ip_allowlist)
    athanor_id = athanor!(ctx)

    # An unencodable allowlist must not become a key: `safe_encode/1`'s "[]"
    # fallback is fail-closed for `scope` (no permissions) but fail-OPEN
    # here, because `validate/3` reads an empty allowlist as "no IP
    # restriction" — the restriction the operator asked for would silently
    # not exist.
    with {:ok, allowlist_json} <- encode_allowlist(ip_allowlist) do
      attrs = %{
        name: name,
        key_hash: hash_key(key),
        key_prefix: String.slice(key, 0, 12),
        scope: safe_encode(scope_list ++ tools),
        ip_allowlist: allowlist_json,
        created_by: ctx.user_id,
        athanor_id: athanor_id
      }

      store_key(
        ctx.instance,
        attrs,
        Map.fetch!(opts, :expectation),
        key,
        name,
        scope_list,
        tools,
        now
      )
    end
  end

  defp encode_allowlist(nil), do: {:ok, nil}

  # The shape is checked here, not only that it encodes. `ip_allowed?/2`
  # matches binary entries only, and the MCP input validator checks
  # `type: array` without descending into `items`, so a key stored with
  # `"ip_allowlist": [1, 2]` would raise on every later `validate/3`: a
  # 500 on the authentication path and a key that can never be used.
  defp encode_allowlist(ip_allowlist) when is_list(ip_allowlist) do
    if Enum.all?(ip_allowlist, &is_binary/1) do
      case Jason.encode(ip_allowlist) do
        {:ok, json} -> {:ok, json}
        {:error, _} -> {:error, :invalid_ip_allowlist}
      end
    else
      {:error, :invalid_ip_allowlist}
    end
  end

  defp encode_allowlist(_), do: {:error, :invalid_ip_allowlist}

  # Written in the issuance transaction: the creator and the athanor
  # locked and reread at the generations the context read, the athanor
  # still the creator's own and the credential the creator
  # holds still live (`Sanctum.Issuance`).
  defp store_key(instance, attrs, expectation, key, name, scope_list, tools, now) do
    case Arca.ApiKeyStorage.create_key(instance, attrs,
           lock: Sanctum.Issuance.lock(expectation),
           verify: Sanctum.Issuance.verify(expectation)
         ) do
      :ok ->
        {:ok, %{api_key: key, name: name, scope: scope_list, tools: tools, created_at: now}}

      {:error, :already_exists} ->
        # The unique index is partial (WHERE NOT revoked), so a violation
        # always means an ACTIVE key holds the name; a revoked key reserves
        # none.
        {:error, :already_exists}

      error ->
        error
    end
  end

  @doc """
  The name of the key that authenticated `ctx`, read as its maker's own
  key: `{:ok, nil}` for a call that is not by a key, `{:error, :not_found}`
  when the key's row is gone.
  """
  @spec name_of(Context.t()) ::
          {:ok, String.t() | nil} | {:error, :not_found | :no_athanor | :database_error}
  def name_of(%Context{api_key_id: nil}), do: {:ok, nil}

  def name_of(%Context{api_key_id: id, user_id: user_id} = ctx)
      when is_binary(id) and is_binary(user_id) do
    case Arca.ApiKeyStorage.get_created_key(Context.actor(ctx), user_id, id) do
      {:ok, row} -> {:ok, row.name}
      {:error, _} = error -> error
    end
  end

  @doc """
  Get a key by name (key value is redacted).
  """
  def get(%Context{} = ctx, name) when is_binary(name) do
    case Arca.ApiKeyStorage.get_key(actor!(ctx), name) do
      {:ok, row} -> {:ok, redact_key(row)}
      {:error, :not_found} -> {:error, :not_found}
      {:error, :database_error} -> {:error, :database_error}
    end
  end

  @doc """
  List all keys (key values are redacted).
  """
  def list(%Context{} = ctx) do
    case Arca.ApiKeyStorage.list_keys(actor!(ctx)) do
      {:ok, rows} ->
        entries = Enum.map(rows, &redact_key/1)
        {:ok, entries}

      error ->
        error
    end
  end

  @doc """
  Revoke the key `key_id` while `name` names it; an omitted id (`nil`)
  names no key (`Arca.ApiKeyStorage.revoke_key/3`).
  """
  def revoke(%Context{} = ctx, name, key_id) when is_binary(name) do
    Arca.ApiKeyStorage.revoke_key(actor!(ctx), name, key_id)
  end

  @doc "Revoke every live key a person created — part of denying them on this server."
  @spec revoke_all_created_by(Prima.Instance.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_all_created_by(instance, user_id) when is_binary(user_id) do
    Arca.ApiKeyStorage.revoke_all_created_by(instance, user_id)
  end

  @doc """
  Re-enable the key `key_id` that a declared restore suspended, one the
  person created. `ctx` is the person's own, in the key's athanor: the
  change (`key.reenable`) is asked first (`Sanctum.Consent.Authz.check/3`,
  which may answer the confirmation signal), and the confirmation is
  consumed in the transaction that writes the key, after its row is
  locked.

  Refusals: `:not_found` for a key that is not the person's, `:revoked`
  for a revoked one, which is never revived, and `:not_suspended` for one
  that already stands; a confirmation's own refusals pass as they are.
  """
  @spec reenable(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def reenable(%Context{} = ctx, key_id) when is_binary(key_id) do
    with :ok <- tenant(ctx),
         {:ok, user_id} <- person(ctx),
         actor = actor!(ctx),
         {:ok, row} <- Arca.ApiKeyStorage.get_created_key(actor, user_id, key_id),
         :ok <- reenablable(row),
         change = reenable_change(row),
         :ok <- Sanctum.Consent.Authz.check(ctx, :restore_reenable, change),
         {:ok, row} <-
           Arca.ApiKeyStorage.reenable(actor, user_id, key_id,
             verify: fn _row ->
               Sanctum.Consent.Authz.consume(ctx, {:restore_reenable, change})
             end
           ) do
      Sanctum.Consent.Authz.consumed(ctx)
      reenabled(ctx.instance, row)
    end
  end

  defp person(%Context{user_id: user_id}) when is_binary(user_id) and user_id != "",
    do: {:ok, user_id}

  defp person(%Context{}), do: {:error, :unauthenticated}

  # Asked before a confirmation is: a key no proof could re-enable asks
  # for none. The write reads the row again under its lock.
  defp reenablable(%{revoked: true}), do: {:error, :revoked}
  defp reenablable(%{suspended: true}), do: :ok
  defp reenablable(%{}), do: {:error, :not_suspended}

  defp reenable_change(row) do
    %{
      operation: "key.reenable",
      arguments: %{"key_id" => row.id},
      resource: row.name,
      details: %{
        "effect" =>
          "Re-enables the API key #{row.name}, suspended when this CYFR was restored " <>
            "from a backup, so its secret authenticates again"
      }
    }
  end

  defp reenabled(instance, row) do
    Sanctum.Telemetry.api_keys_changed(instance, row.athanor_id)
    {:ok, redact_key(row)}
  end

  @doc """
  Rotate a key - issues a new secret for the same name and settings.
  Issuing a secret that outlives the session is a sensitive change
  (`credential_issuance`), decided here, as it is at `create/3`, of the key
  the name names as it is asked: one that took the name since is not
  replaced by that answer (`{:error, :replaced}` where it did so last).

  A name no key has is refused before anything is confirmed
  (`{:error, :not_found}`), and so is a key a declared restore suspended
  (`{:error, :suspended}`): its successor would stand unsuspended, so it is
  re-enabled first (`reenable/2`).
  """
  def rotate(%Context{} = ctx, name, issuance \\ []) when is_binary(name) and is_list(issuance) do
    actor = actor!(ctx)

    with {:ok, row} <- unsuspended(Arca.ApiKeyStorage.get_key(actor, name)),
         {:ok, {scope_list, tools}} <- stored_scope(row.scope),
         :ok <-
           Sanctum.Consent.Authz.confirm(ctx, :credential_issuance, %{
             operation: "key.rotate",
             arguments: %{name: name, key_id: row.id},
             resource: name
           }),
         {:ok, expectation} <- Sanctum.Issuance.expectation(ctx, issuance) do
      rotate_row(expectation, actor, row, scope_list, tools)
    end
  end

  defp unsuspended({:ok, %{suspended: true}}), do: {:error, :suspended}
  defp unsuspended(read), do: read

  defp rotate_row(expectation, actor, %{id: id, name: name}, scope_list, tools) do
    new_key = generate_key()
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    case Arca.ApiKeyStorage.rotate_key(
           actor,
           name,
           id,
           hash_key(new_key),
           String.slice(new_key, 0, 12),
           lock: Sanctum.Issuance.lock(expectation),
           verify: Sanctum.Issuance.verify(expectation)
         ) do
      :ok ->
        {:ok, %{api_key: new_key, name: name, scope: scope_list, tools: tools, rotated_at: now}}

      error ->
        error
    end
  end

  @doc """
  Validate an API key and return its metadata.

  This function checks if the key exists and is neither revoked
  (`{:error, :revoked}`) nor suspended by a declared restore
  (`{:error, :suspended}`). A string without the key prefix is
  `{:error, :invalid_key_format}`.

  ## Options

  - `:client_ip` - The caller's resolved client IP. A key with an IP
    allowlist is rejected when this is absent: no IP means the restriction
    cannot be proven satisfied, so validation fails closed.

  ## Examples

      iex> {:ok, meta} = Sanctum.ApiKey.validate(instance, "cyfr_sk_...", client_ip: "192.168.1.10")
      iex> meta.name
      "my-key"
  """
  def validate(%Prima.Instance{} = instance, key, opts \\ []) when is_binary(key) do
    client_ip = Keyword.get(opts, :client_ip)

    if looks_like_key?(key) do
      validate_key_against_store(instance, key, client_ip)
    else
      # Equalize the malformed-key fast path with the store-lookup path so a
      # missing/foreign prefix is not distinguishable by response timing.
      _ = hash_key(key)
      {:error, :invalid_key_format}
    end
  end

  # API keys are athanor credentials: the key hash (192-bit, globally unique)
  # IS the credential, and the athanor is read back FROM the stored key row —
  # never from the request or the creating user's current standing. A
  # single untenanted hash lookup is therefore correct and authoritative; the
  # tenant binding is enforced on the resulting Context via require_tenant!
  # (see Sanctum.ApiKey.context_from_metadata/3), not at lookup time.
  #
  # A key is a standing channel of its athanor: it stops when the athanor is
  # archived or its creator is denied on this server.
  defp validate_key_against_store(instance, key, client_ip) do
    case Arca.ApiKeyStorage.get_key_by_hash(instance, hash_key(key)) do
      {:error, :not_found} ->
        {:error, :invalid_key}

      # Return a storage outage without treating the credential as invalid.
      {:error, :database_error} ->
        {:error, :database_error}

      {:ok, %{revoked: true}} ->
        {:error, :revoked}

      # A declared restore suspended it: it authenticates nothing until
      # its person re-enables it (`reenable/2`).
      {:ok, %{suspended: true}} ->
        {:error, :suspended}

      {:ok, row} ->
        ip_allowlist = decode_allowlist(row.ip_allowlist)

        cond do
          not Sanctum.Tenancy.channel_active?(instance, row.athanor_id, row.created_by) ->
            {:error, :channel_closed}

          # A restriction that cannot be read admits no address.
          ip_allowlist == :corrupt ->
            {:error, :ip_not_allowed}

          ip_allowlist in [nil, []] ->
            key_metadata(instance, row)

          # An allowlisted key with no caller-supplied IP fails closed:
          # absence of the IP is not proof the restriction is satisfied
          # (Sanctum.ClientIp.resolve/1 is total, so every request path
          # can supply one).
          client_ip == nil ->
            {:error, :ip_not_allowed}

          ip_allowed?(client_ip, ip_allowlist) ->
            key_metadata(instance, row)

          true ->
            {:error, :ip_not_allowed}
        end
    end
  end

  # A stored scope no rule admits makes the key authenticate nothing.
  defp key_metadata(instance, row) do
    with {:ok, {scope_list, _tools}} <- stored_scope(row.scope),
         {:ok, binding} <- key_binding(instance, row) do
      {:ok, row |> build_key_metadata(scope_list) |> Map.put(:credential_binding, binding)}
    end
  end

  # What a key's context was established against: the key itself, its
  # creator's generation and its athanor's. A key one of the server's own
  # principals created has no person behind it and carries no binding: it
  # keeps its primary authentication and can issue nothing. A creator with
  # no row that is none of those principals names nobody, and the key is
  # refused as `channel_active?/2` refuses it.
  defp key_binding(instance, %{id: id, created_by: creator, athanor_id: athanor_id}) do
    case Sanctum.Tenancy.generation_snapshot(instance, creator || "", athanor_id) do
      {:ok, snapshot} ->
        {:ok,
         %{
           source_kind: :api_key,
           source_id: id,
           user_generation: snapshot.user_generation,
           athanor_generation: snapshot.athanor_generation
         }}

      {:error, :not_found} ->
        if Sanctum.Tenancy.synthetic_principal?(creator),
          do: {:ok, nil},
          else: {:error, :channel_closed}

      {:error, :unavailable} ->
        {:error, :database_error}
    end
  end

  @doc """
  Build an athanor-scoped `Sanctum.Context` from validated API-key metadata.

  Builds an API-key context from the stored key row, for a request that
  came in by the door `via` (`Prima.Via`). The `athanor_id` comes
  from that row, and is the one athanor the context works in: a key works
  in the athanor it was minted in alone (`Sanctum.Context.focus/2`). The
  namespace is the creator's personal slug from `Sanctum.Namespace.lookup/2`,
  or nil when no slug is recorded (the namespace is identity-only, so the
  key still works, and the lookup's miss is logged).

  The caller is responsible for the tenant gate
  (`Sanctum.Context.require_tenant!/1`) after building — an athanor-less key
  is rejected by `Sanctum.TenantPolicy`.
  """
  @spec context_from_metadata(Prima.Instance.t(), map(), Prima.Via.t()) :: Sanctum.Context.t()
  def context_from_metadata(instance, metadata, via) when is_map(metadata) do
    permissions =
      metadata.scope
      |> List.wrap()
      |> Enum.map(&Sanctum.Atoms.safe_to_permission_atom/1)
      |> Enum.filter(&is_atom/1)

    # namespace is identity-only (not path-bearing), so a nil is fine. An
    # orphaned key (owner's namespace gone from their users row) still works —
    # log it so operators can spot keys worth revoking.
    namespace = Sanctum.Namespace.lookup(instance, metadata[:user_id])

    if is_nil(namespace) do
      Logger.warning(
        "[Sanctum.ApiKey] API key namespace lookup returned nil — " <>
          "user_id=#{inspect(metadata[:user_id])} " <>
          "api_key_id=#{inspect(metadata[:id])}. The owning user's " <>
          "namespace is not recorded; consider revoking the key."
      )
    end

    Context.build(
      instance: instance,
      user_id: metadata[:user_id],
      namespace: namespace,
      athanor_id: metadata[:athanor_id],
      permissions: permissions,
      scope: :athanor,
      auth_method: :api_key,
      # The key's id and the binding that names it, stamped together here
      # and nowhere else.
      api_key_id: metadata[:id],
      credential_binding: metadata[:credential_binding],
      via: via,
      authenticated: true
    )
  end

  defp build_key_metadata(row, scope_list) do
    %{
      id: row.id,
      name: row.name,
      scope: scope_list,
      ip_allowlist: decode_stored(row.ip_allowlist, nil, "ip_allowlist"),
      user_id: row.created_by,
      athanor_id: row.athanor_id
    }
  end

  @doc """
  Check if a client IP is allowed by the key's IP allowlist.

  Supports:
  - Exact IP match (e.g., "192.168.1.10")
  - CIDR notation (e.g., "192.168.1.0/24")

  ## Examples

      iex> Sanctum.ApiKey.ip_allowed?("192.168.1.10", ["192.168.1.0/24"])
      true

      iex> Sanctum.ApiKey.ip_allowed?("10.0.0.1", ["192.168.1.0/24"])
      false

      iex> Sanctum.ApiKey.ip_allowed?("192.168.1.10", ["192.168.1.10"])
      true
  """
  def ip_allowed?(client_ip, allowlist) when is_binary(client_ip) and is_list(allowlist),
    do: Enum.any?(allowlist, &entry_admits?(client_ip, &1))

  # The match is `Prima.Cidr.match?/2`'s, an IPv4-mapped IPv6 address
  # matched against an IPv4 range by its embedded IPv4 form. An entry that
  # names no address or range admits nothing and is logged for the
  # operator who wrote it.
  defp entry_admits?(client_ip, entry) do
    cond do
      Prima.Cidr.match?(client_ip, entry) ->
        true

      Prima.Cidr.parse_cidr(entry) != :error or Prima.Cidr.parse_ip(entry) != :error ->
        false

      true ->
        Logger.warning(
          "[Sanctum.ApiKey] allowlist entry #{inspect(entry)} is neither an IP like " <>
            "'192.168.1.10' nor a CIDR like '192.168.1.0/24'; it admits nothing"
        )

        false
    end
  end

  # Whether `key` carries the API-key prefix (`Prima.CredentialShape`).
  defp looks_like_key?(key), do: String.starts_with?(key, Prima.CredentialShape.api_key_prefix())

  @doc """
  Whether the key a context acts with may start `target`, now or by what
  it sets to run later (a schedule, a feed, a webhook), which runs with
  no key of its own: `{:reagent, reference}`, the reagent a run is rooted
  at, or `{:outside, name}`, an outside server's `server:tool`. The
  caller says which kind it starts; the name never decides it. A context of no key, and a key with no
  tools, may; a key with tools may start only those it lists of that
  kind: a reagent whatever its version, an outside tool exactly as
  written. A key whose row cannot be read now (revoked, suspended, gone)
  starts nothing.
  """
  @spec admit_tool(Context.t(), {:reagent | :outside, String.t()}) ::
          :ok | {:error, :key_tool_not_named | :invalid_api_key | :database_error}
  def admit_tool(%Context{api_key_id: nil}, {kind, _name}) when kind in [:reagent, :outside],
    do: :ok

  def admit_tool(%Context{api_key_id: api_key_id} = ctx, {kind, name} = target)
      when is_binary(api_key_id) and kind in [:reagent, :outside] and is_binary(name) do
    case Arca.ApiKeyStorage.get_key_by_id(actor!(ctx), api_key_id) do
      {:ok, row} ->
        case stored_scope(row.scope) do
          {:ok, {_scope_list, []}} -> :ok
          {:ok, {_scope_list, tools}} -> named(tools, target)
          {:error, :invalid_key} -> {:error, :invalid_api_key}
        end

      {:error, :database_error} ->
        {:error, :database_error}

      {:error, _gone} ->
        {:error, :invalid_api_key}
    end
  end

  # A reagent target matches only an entry's reference, by its name
  # whatever the version; an outside target only an outside entry, as
  # written. An outside server named like a kind letter has no entry
  # that can name it, so a narrowed key is refused its tools.
  defp named(tools, {:reagent, reference}) do
    with {:ok, name} <- Prima.EntryRef.to_name_ref(reference),
         true <- name in Enum.filter(tools, &entry?/1) do
      :ok
    else
      _ -> {:error, :key_tool_not_named}
    end
  end

  defp named(tools, {:outside, name}) do
    if name in Enum.reject(tools, &entry?/1),
      do: :ok,
      else: {:error, :key_tool_not_named}
  end

  # ============================================================================
  # Permissions and tools
  # ============================================================================

  # Anything but a list of known permission names is refused whole,
  # naming its first other entry, never read as the default: a caller's
  # mistake must not become permissions it did not ask for. The entries
  # outside the vocabulary are collected rather than searched for, so an
  # entry that is itself nil cannot read as none found.
  defp permissions_of(absent) when absent in [nil, []],
    do: {:ok, @presets |> hd() |> elem(1)}

  defp permissions_of(scope) when is_list(scope) do
    case Enum.reject(scope, &(&1 in @permission_names)) do
      [] -> {:ok, Enum.uniq(scope)}
      [unknown | _] -> {:error, {:unknown_permission, unknown}}
    end
  end

  defp permissions_of(other), do: {:error, {:unknown_permission, other}}

  defp tools_of(absent) when absent in [nil, []], do: {:ok, []}

  defp tools_of(tools) when is_list(tools) do
    Enum.reduce_while(tools, {:ok, []}, fn tool, {:ok, acc} ->
      case versionless(tool) do
        {:ok, name} -> {:cont, {:ok, [name | acc]}}
        :error -> {:halt, {:error, {:invalid_tool, tool}}}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, names |> Enum.reverse() |> Enum.uniq()}
      refused -> refused
    end
  end

  defp tools_of(other), do: {:error, {:invalid_tool, other}}

  # A listed tool is one of two kinds, told apart by what precedes its
  # first `:`. A reference's kind there (`r`, `t`, or a source kind)
  # makes it an entry, named as a person names one they run, without its
  # version, so the key keeps running it across updates. Anything else is
  # an outside server's tool, `server:tool`, kept as written. So an
  # outside server named like a kind cannot have its tools listed on a
  # key.
  defp versionless(tool) when is_binary(tool) do
    if entry?(tool) do
      with {:ok, %Prima.EntryRef{version: nil} = ref} <- Prima.EntryRef.parse(tool),
           :ok <- Prima.EntryRef.validate_kind(ref.kind),
           :ok <- Prima.EntryRef.validate_namespace(ref.namespace),
           :ok <- Prima.EntryRef.validate_name(ref.name) do
        {:ok, Prima.EntryRef.to_name_ref(ref)}
      else
        _ -> :error
      end
    else
      outside_tool(tool)
    end
  end

  defp versionless(_), do: :error

  defp entry?(name) do
    case String.split(name, ":", parts: 2) do
      [prefix, _rest] -> Prima.EntryRef.kind_prefix?(prefix)
      _no_colon -> false
    end
  end

  defp outside_tool(name) do
    if String.valid?(name) and name =~ ~r/\A[^\s:[:cntrl:]]+:[^\s[:cntrl:]]+\z/,
      do: {:ok, name},
      else: :error
  end

  # The stored list split into its permissions and its tools. Every entry
  # is exactly a known permission or a tool's name as `tools_of/1` stores
  # it; any other entry, or a column that is no list, makes the key
  # invalid rather than being dropped, since a dropped entry could have
  # been the one that narrowed it. The parse is strict: an empty or absent
  # column is no list either, never read as an empty one. The line names
  # the column's size, never its bytes.
  defp stored_scope(json) do
    case Prima.Json.decode(json) do
      {:ok, list} when is_list(list) ->
        {permissions, tools} = Enum.split_with(list, &(&1 in @permission_names))

        if Enum.all?(tools, &(versionless(&1) == {:ok, &1})),
          do: {:ok, {permissions, tools}},
          else: unreadable_scope("holds an entry no rule admits", json)

      {:ok, _not_a_list} ->
        unreadable_scope("holds an entry no rule admits", json)

      {:error, :invalid_json} ->
        unreadable_scope("is not valid JSON", json)
    end
  end

  defp unreadable_scope(problem, json) do
    size = if is_binary(json), do: byte_size(json), else: 0
    Logger.warning("[Sanctum.ApiKey] stored scope #{problem} (#{size} bytes)")
    {:error, :invalid_key}
  end

  # ============================================================================
  # Internal
  # ============================================================================

  defp generate_key, do: Prima.CredentialShape.mint(:api_key)

  defp hash_key(key), do: :crypto.hash(:sha256, key)

  # A key whose stored scope no rule admits authenticates nothing
  # (`key_metadata/1`); it is still listed, holding nothing and marked
  # `scope_unreadable`, so its person can find it and revoke it.
  defp redact_key(row) do
    {scope_list, tools, unreadable} =
      case stored_scope(row.scope) do
        {:ok, {scope_list, tools}} -> {scope_list, tools, false}
        {:error, :invalid_key} -> {[], [], true}
      end

    %{
      id: row.id,
      name: row.name,
      key_prefix: (row.key_prefix || "") <> "...",
      suspended: row.suspended == true,
      scope: scope_list,
      tools: tools,
      scope_unreadable: unreadable,
      ip_allowlist: decode_stored(row.ip_allowlist, nil, "ip_allowlist"),
      created_at: Prima.Time.iso8601(row.inserted_at),
      rotated_at: Prima.Time.iso8601(row.rotated_at)
    }
  end

  # The athanor every key path keys on, behind the tenant chokepoint: an
  # athanor-less context raises before it can touch any row.
  defp athanor!(%Context{} = ctx), do: Context.athanor!(ctx)

  # The actor the key rows are read and written under, behind the
  # product-boundary refusal: `athanor!/1` raises
  # `Sanctum.UnauthorizedError` for an unresolved tenant, so only a
  # resolved context reaches Arca and the storage refusal is unreachable
  # from here.
  defp actor!(%Context{} = ctx) do
    _ = athanor!(ctx)
    Context.actor(ctx)
  end

  defp safe_encode(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> "[]"
    end
  end

  # A stored JSON column that does not decode reads as its default. The
  # line names the column and its size, never its bytes.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Sanctum.ApiKey] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end

  @doc """
  A key's stored `ip_allowlist` column as every admission reads it: valid
  JSON holding only strings is the list, an absent column (`nil`) is no
  restriction, and anything else, an empty string included, is
  `:corrupt`, a security row that admits no address. The warning names
  the column and its size, never its bytes.
  """
  @spec decode_allowlist(String.t() | nil) :: [String.t()] | nil | :corrupt
  def decode_allowlist(nil), do: nil

  def decode_allowlist(json) when is_binary(json) do
    case Prima.Json.decode(json) do
      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: list,
          else: corrupt_allowlist("is not a list of strings", json)

      {:ok, _other} ->
        corrupt_allowlist("is not a list of strings", json)

      {:error, :invalid_json} ->
        corrupt_allowlist("is not valid JSON", json)
    end
  end

  defp corrupt_allowlist(problem, json) do
    Logger.warning("[Sanctum.ApiKey] stored ip_allowlist #{problem} (#{byte_size(json)} bytes)")
    :corrupt
  end
end
