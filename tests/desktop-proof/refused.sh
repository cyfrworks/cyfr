# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# What a CYFR refused, for the record of a proof that failed against it,
# sourced by home.sh and tests/setup-proof/app.sh.

# Every decision the one open CYFR refused, oldest first, a line each: when,
# the tool and its action ("-" for none), the refusal's class and its reason,
# as its decision log holds them, which is no argument and no credential;
# last, how many there are. Where its node did not answer, what it said in
# their place. `$@` is the command that runs its own `cyfr` (release.sh's
# cell_cyfr, or docker exec).
refused_by() {
  local said
  said="$("$@" rpc '[instance] = Cyfr.Instances.open_instances()
    Arca.Instance.bind(instance, fn ->
      rows = Arca.Repo.query!("SELECT inserted_at, tool, action, refusal_class, reason FROM decision_logs WHERE refusal_class IS NOT NULL ORDER BY inserted_at").rows
      for row <- rows, do: IO.puts("REFUSED=" <> Enum.map_join(row, " ", &to_string(&1 || "-")))
      IO.puts("REFUSED=#{length(rows)} in all")
    end)' 2>&1)" || true
  if grep -q '^REFUSED=.* in all$' <<<"$said"; then sed -n 's/^REFUSED=//p' <<<"$said"; else tail -n 20 <<<"$said"; fi
}
