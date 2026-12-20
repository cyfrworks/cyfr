# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What a CYFR refused, for the record of a proof that failed against it,
# sourced by home.sh and tests/setup-proof/app.sh.

# Every decision the one open CYFR refused, oldest first, a line each: when,
# the refusal's class and the operation's name; last, how many there are.
# Fields alone, each one of a fixed set: a class is the refusal table's, an
# operation one this CYFR declares or the device channel's own, and anything
# else is "other", so no line holds a word a person, a program or an error
# wrote. "-" is a refusal of no operation, a first connection's among them.
# One whose node did not answer says that alone. It always succeeds, so a
# cleanup goes on past it. `$@` is the command that runs its own `cyfr`,
# bounded (timeout).
refused_by() {
  local said
  said="$("$@" rpc '[instance] = Cyfr.Instances.open_instances()
    classes = Enum.map(Prima.Refusal.classes(), &to_string/1)
    channel = ~w(capabilities keepalive renew)
    time = fn at -> with {:ok, at, _} <- DateTime.from_iso8601(to_string(at)), do: DateTime.to_iso8601(at), else: (_ -> "other") end
    class = &if(&1 in classes, do: &1, else: "other")
    operation = fn
      nil, nil -> "-"
      "device", action -> if action in channel, do: "device." <> action, else: "other"
      tool, action -> if action != nil and action in Sanctum.Catalog.tool_actions(tool), do: tool <> "." <> action, else: "other"
    end
    Arca.Instance.bind(instance, fn ->
      rows = Arca.Repo.query!("SELECT inserted_at, refusal_class, tool, action FROM decision_logs WHERE refusal_class IS NOT NULL ORDER BY inserted_at").rows
      for [at, refused, tool, action] <- rows, do: IO.puts("REFUSED=#{time.(at)} #{class.(refused)} #{operation.(tool, action)}")
      IO.puts("REFUSED=#{length(rows)} in all")
    end)' 2>/dev/null)" || true
  if grep -q '^REFUSED=[0-9]* in all$' <<<"$said"; then
    sed -n 's/^REFUSED=//p' <<<"$said"
  else
    echo "its refusals could not be read"
  fi
}
