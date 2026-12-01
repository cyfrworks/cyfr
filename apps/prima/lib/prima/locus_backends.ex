# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.LocusBackends do
  @moduledoc """
  The wire between CYFR's programs controller (`Opus.Programs`, and the
  owners that speak over its sessions, such as `Emissary.External.Server`)
  and the backends service Locus serves: the programs CYFR registers, one
  owner per athanor and `mcp_servers` row. The second service of the
  `cyfr-locus/v1` domain beside `Prima.BuilderProtocol`. Data and codec
  only — no process and no HTTP live here.
  `tests/fixtures/locus_backends.json` holds the vectors every end
  reproduces.

  The wire carries processes and their bytes, never what they mean. A
  session is opened in one of two modes. In mode `run` a program is a
  process whose lines go to and from one owner, which speaks whatever
  protocol it speaks over them (Emissary MCP to an `mcp` program, the
  brain wire, `Opus.Brain.Wire`, to a `driven` one). In mode `terminal` it
  is a process on a pseudo-terminal of a size the owner sets, whose raw
  bytes go both ways, for a person at a terminal.

  ## Routes

  | Operation | Route | Body | Answer |
  |---|---|---|---|
  | `:health` | `/locus/v1/backends/health` | `{"version": 9}` | unauthenticated |
  | `:control` | `/locus/v1/backends/control` | a control message | its answer, or a refusal |
  | `:session` | `/locus/v1/backends/session` | a session message | its answer, or a refusal |
  | `:close` | `/locus/v1/backends/close` | a close | `status` `closed`, or a refusal |

  Every answer carries `x-cyfr-boot` (`boot_header/0`), the service's
  lifetime, which a control message names back.

  ## The listener

  Every route is a `POST`. Another method, a path that is none of the
  four routes nor the pool's (`Prima.LocusPool.route/0`, served for this
  role under its pool key), or a request carrying more than one
  `x-cyfr-auth` header, is refused before its body: `bad_request` for the
  first two, `unauthorized` for the third. A body is read within its
  route's bound: `max_control_bytes/0` for a control message and a close,
  `max_session_bytes/0` for a session message, 4,096 bytes for health; one
  whose declared length is past it is refused `too_large` (413) unread,
  and one that runs past it `too_large` once it does. Every refusal made
  before the body is read closes the connection, its body unread; one
  made after keeps it.

  A control message is refused, in order: a header that does not verify
  under the control key (`unauthorized`, "Authentication"); a header whose
  `boot` is neither this service's nor `-` (`stale_boot`); a sequence
  already passed (`stale_control`, "Applying a control message"); a body past
  its bound (`too_large`) or not the one its header hashed
  (`unauthorized`); a body that does not read (`read_control/1`, refused
  as `refusal_for/1` names it); a `hello` whose header names a boot, or
  another type whose header names none (`stale_boot`); and, as it is
  applied, a sequence overtaken on its way (`stale_control`).

  A session message is refused, in order: a header that does not verify,
  as an invoke under the key of the owner version it names
  (`unauthorized`); a `boot` not this service's (`stale_boot`); an owner
  not running at exactly the header's generation and epoch
  (`unknown_owner` for none routed, `stale_epoch` for a later version
  routed, `epoch_ahead` for an earlier one, `lapsed` for one draining); a
  nonce ("Nonces"); a body past its bound (`too_large`) or not the one
  hashed (`unauthorized`); the owner and the nonce again; a body that does
  not read (`read_session/1`), or that names another owner or epoch than
  its header (`bad_request`); then the session's own refusals ("Session
  messages").

  A close is refused, in order: a header that does not verify
  (`unauthorized`); a `boot` not this service's (`stale_boot`); a nonce,
  before its body; a body past `max_control_bytes/0` (`too_large`) or not
  the one hashed (`unauthorized`); the nonce again; a body that does not
  read (`read_close/1`), or that names another owner or epoch than its
  header (`bad_request`). It asks nothing of the owner's standing ("A
  close").

  A health body is exactly `{"version": 9}`
  (`read_health/1`), answered `{"version": 9}` with no
  authentication; another version, or none, is refused `version`, and
  anything else `bad_request`.

  ### Nonces

  A session message's and a close's nonce is its owner version's: one
  seen at that version within its window is `replay`, and a version
  holding `max_nonces/0` live nonces refuses another `nonce_cache_full`
  (503). A nonce is kept through its header's `ts` plus
  `nonce_window_ms/0`, so at the window's last millisecond it is still
  `replay`. It is recorded once its body proves to be the one its header
  hashed, whatever that body then reads as: a body refused `unauthorized`
  for its hash, or `too_large`, spends none, and one that is the body
  hashed but no message (`bad_request`) spends it.

  ## Control messages (`encode_control/1`, `read_control/1`)

  A member marked `?` is optional: absent when it has no value, and never
  `null`, the presence rule of every wire of the island; a present member
  holds a value of its form. Every body and every answer, the health
  probe's included, carries `"version"` (`version/0`); a body at another version, or without one, is
  read as `{:error, {:version, presented}}` before its `type` is, and
  refused `version` (`refusal_for/1`). Each type has exactly its members:

  | Type | Members | Answer (`encode_answer/2`, `read_answer/2`) |
  |---|---|---|
  | `hello` | `g`, `cyfr_boot` | `boot`, `pool{size, free}` |
  | `reconcile` | `keep[{athanor, server, e}]` | `released[{athanor, server, g, e}]` |
  | `sync` | `owner{athanor, server}`, `athanor_memory_bytes?`, `e`, `lease_ms`, `idle_ms`, `programs[]`, `sealed` | `status`, `programs[{name, status}]` |
  | `renew` | `lease_ms`, `owners[{athanor, server, e}]` | `renewed[{athanor, server, e, state}]`, `unknown[{athanor, server, e}]` |
  | `release` | `owners[{athanor, server, e}]` | `released[{athanor, server, g, e}]` |
  | `status` | `owners[{athanor, server}]` | `owners[{athanor, server, g, e, state, lease_ms_left, programs[]}]` |
  | `home` | `op`, `athanor`, `home_id` | `home_id`, `state` |
  | `homes` | none | `homes[]` |
  | `remove_disk` | `athanor` | `athanor`, `state` |

  A sync's program is `{name, command, env_names, home, home_max_bytes?,
  hosts?, packs?}`: a `name` of lowercase letters, digits and
  hyphens, a `command` meeting `check_command/1`, the `env_names` its sealed
  environment carries (each an uppercase variable name, none reserved:
  `reserved_env_names/0`, `reserved_env_prefixes/0`), its `home`
  (`"scratch"`, scrubbed at retirement, or `"kept"`, the program row's own
  folder, which survives retirement), for a kept home only its
  `home_max_bytes` (absent: the homes volume is the only bound), and its
  `hosts`, the only hosts its processes
  may reach beside the resolver and the deployment's private hosts
  (`Prima.KeeperProtocol.valid_hosts?/1`), resolved when each process
  starts and held there by the island's egress guard on the addresses they
  resolved to (absent: public hosts), and `packs`, `true` for a program
  whose sessions load the person's packs (absent: none). An `open` whose hosts resolve to no
  address is refused `hosts_unresolved`, and one the guard does not hold to
  them `guard_unavailable`; neither starts. `sealed` is the environment
  `seal/5` sealed to the owner and the service's lifetime.

  A session's memory is admitted by the machine's one pool alone
  (`Prima.LocusPool`), and nothing here reports it. A sync's
  `athanor_memory_bytes`, a positive count of bytes, is the ceiling of the
  owner's athanor on what its sessions hold in that pool (absent: none but
  the pool's). An open the pool finds no room for within its wait is
  refused `capacity` with `held` (`Prima.LocusPool.encode_held/1`): what
  the session needs, what was free, the charges of the owner's own
  athanor and everyone else's as one sum. A `capacity` for the uids of
  the box's pool carries no `held`.

  A status reports each program as `{name, status, restarts, error?,
  stderr_tail?, stderr_bytes?, home, home_bytes?, over_cap, sessions}`:
  its status (`program_statuses/0`: `idle` with no process running,
  `running` with one, `failed` once `max_crashes/0` processes of one
  session key crashed within `crash_window_ms/0`), the processes that
  crashed since its sync, the last crash (absent before one), for a
  scratch program the masked tail of its stderr (`stderr_tail`) and for a
  kept one only how many bytes of stderr its process wrote (`stderr_bytes`,
  "The buffer"), since a
  kept home's contents are the person's and its stderr may carry them; its
  home mode, the bytes its kept homes last measured (absent for a scratch home
  or one never measured), whether one of them is over its cap, and its running
  sessions.

  A `homes` message names nothing and is answered with the id of every
  kept home the box holds (`homes[]`), so the controller can retire the
  homes whose program row no longer exists.

  A `home` message acts on one kept home of one athanor: `op` `reset` ends
  every session in the home `home_id` names and makes it again empty
  (`state` `empty`); `op` `retire` ends them and removes the home
  (`state` `absent`); neither touches the athanor's other homes, nor the
  disk they are on, its `/work` or its uid. The box makes a home at the
  first `open` that names it, on its athanor's disk, which it makes too,
  under a uid it draws from the kept-home range its keeper is given, when
  the athanor has none yet. A home that work
  in flight will still make, an `open` being prepared in it (its place or
  its home in the making) or an earlier make or reset of it, a change of
  it still running, or a home whose athanor's disk is being removed, is
  refused `conflict`: it is busy, not gone, and its caller may send the
  message again once that has finished. The box sends a refused `retire`
  again by itself, and answers a refused `reset` to its caller as refused
  and forgets it.

  A `remove_disk` message removes the athanor's disk whole: every kept
  home on it, its `/work`, the keeper's copy of the person's packs, and
  its uid. The box ends every session of the athanor's owners first, and
  the keeper ends what is left of the person's work, a VM of theirs among
  it, before anything is removed. It is answered `state` `removed` once
  that is done or there was no disk, and `removing` where the person's
  work, their VM among it, had not ended within its bound, which the
  keeper goes on with, trying again at each of its starts.
  It is refused `conflict` while an `open` of that athanor is being
  prepared (its place or its home in the making), a change of one of its
  homes runs, or another removal of its disk runs, nothing changed; an
  open held behind its key ("Session messages") and the service's own
  measure of a home are no such work. A removal admitted, past that
  check, retires the owners of the athanor that exist as it begins,
  running, draining or lapsed, before anything else ("Applying a control
  message"), so every answer it is given but `conflict` leaves none of the
  owners it found: a grant of one of them already on the wire meets
  `unknown_owner` at the listener, and its renewal `unknown`, and the
  controller syncs again. An owner of the athanor synced after the
  removal began is admitted, every `open` of it is `unavailable` until the
  removal has answered, and it stays afterwards. A removal refused before
  it is applied (`stale_control` among the listener's refusals) changes
  nothing. Any
  other answer, `unavailable` among them, says nothing of
  the disk: the keeper may have marked the removal, which it then goes
  on with, or not. `unavailable` is the answer where the
  keeper keeps no homes, refused the removal, lost its channel, or did
  not answer within `remove_disk_wait_ms/0`, the bound the service
  answers a `remove_disk` within; a caller that waits past it hears the
  service's answer. Asked again, a removal answers the same: `removed`
  once there is no disk.

  A `home`, a `remove_disk` and a `homes` are applied in the order of
  their sequence like every control message, but their work runs beside
  the messages after them and each is answered when it is done, so a
  removal that takes minutes holds no renewal. A message overtaken on its way is refused
  `stale_control` and nothing of it is applied. A control message is
  answered at its own work's bound and never refused for taking long: a
  `remove_disk` within `remove_disk_wait_ms/0`; a `home`, a `homes` and a
  `status` when the keeper answers what they ask of it, `unavailable`
  where it does not. A `status`'s answer waits for the service's room to
  answer it ("The buffer") at most `close_wait_ms/0`, and is refused
  `unavailable` past it.

  ### Applying a control message

  The service applies control messages one at a time, in the order of
  their `(gen, seq)`, each only if it is above every one applied before;
  the sequence a header names is checked before its body is read and
  again as it is applied. A `hello` names, in `g` and `cyfr_boot`, its
  header's generation and CYFR boot, else it is refused `bad_request`; it
  is answered with the service's boot and the backends pool's `size` and
  `free` uids as the keeper reports them, `unavailable` where it does not.

  | Message | Rule |
  |---|---|
  | `sync` below the routed owner's `(g, e)` | `stale_epoch` |
  | `sync` at it, defining other programs | `conflict` |
  | `sync` at it while the owner drains | `lapsed` |
  | `sync` at it | its lease runs `lease_ms` from now, its idle period and athanor ceiling are the sync's; answered as its programs stand |
  | `sync` above it, or no owner routed | its environment opened; the routed owner retired, then the new one admitted, every program `idle` |
  | `renew` | each owner running at exactly the header's `g` and the entry's `e` with a live lease is `renewed` for `lease_ms`; every other entry `unknown` |
  | `release` | each named owner, running or lapsed, at or below the header's `g` and the entry's `e` is retired and answered `released` |
  | `reconcile` | each owner, running or lapsed, not at exactly the header's `g` and its `keep` entry's `e` is retired and answered `released`; an owner it keeps stays as it is, a lapsed one lapsed |
  | `status` | each named owner routed, running or draining, with its programs as their sessions stand |

  A release compares versions in version order, generation first: an
  owner at `g` 3 and `e` 7 is below a release whose header names `g` 4 and
  whose entry names `e` 6, and is retired.

  Two syncs define the same programs when they name the same programs in
  the same order, each with the same members, its `env_names` compared
  as a set. A sync's sealed environment opens, for its owner version and
  this boot (`open/4`), to a JSON object naming exactly its programs,
  each a JSON object naming exactly that program's `env_names`, every
  value a string; any other is refused `bad_request` and nothing of the
  sync is applied.

  An owner retired leaves routing at once and its sessions end with the
  stop grace (`stop_grace_ms/0`): its later messages are `stale_epoch` where a sync at a later
  version of its row retired it, and `unknown_owner` where a release, a
  reconcile or a removal did. An owner is lapsed from its lease's end, at
  the very millisecond its sync's or renewal's instant plus `lease_ms`
  names and after:
  it stays routed while its sessions end with the stop grace, its session
  messages and a sync at its version are answered `lapsed`, a renewal
  finds it `unknown` (a renewal renews a live lease alone) and a status
  reports it `draining`, until a sync at another version, a release, a
  reconcile or a removal retires it. Whether the service marks it lapsed
  when its lease's end passes or when a message first finds the lease
  passed, no answer differs.

  An owner's `athanor` and `server` are signed field text
  (`Prima.MacEnvelope`); a generation `g` and an epoch `e` are positive
  integers. `lease_ms` is at most `max_lease_ms/0` and `idle_ms` at most
  `max_idle_ms/0`, each at least 1. A sync names 1 to `max_programs/0`
  programs. A status names at most `max_status_owners/0` owners, and its
  answer is at most `max_status_answer_bytes/0` bytes, refused whole past
  either bound.

  ## Session messages (`encode_session/1`, `read_session/1`)

  A session is one running process of one program, the one process of a
  lifetime ("A lifetime") of one `(program, home_id, key, mode)`, with a
  sequence-numbered buffer of what
  its stdout writes: lines in mode `run`, chunks of bytes in mode
  `terminal`. Each message names its owner and epoch, which must be the
  ones its signature names:

  | Type | Members | Answer (`encode_session_answer/2`, `read_session_answer/2`) |
  |---|---|---|
  | `open` | `owner`, `e`, `program`, `home_id?`, `key`, `mode`, `lifetime`, `argv[]`, `rows?`, `cols?`, `packs?` | `status`, `session`, `resumed` |
  | `send` | `owner`, `e`, `session`, `lines[]` | `status`, `ended_by?` |
  | `recv` | `owner`, `e`, `session`, `after`, `max_wait_ms` | `lines[{seq, text}]`, `dropped`, `running`, `exit_code?`, `ended_by?` |
  | `input` | `owner`, `e`, `session`, `bytes` | `status`, `ended_by?` |
  | `output` | `owner`, `e`, `session`, `after`, `max_wait_ms` | `chunks[{seq, bytes}]`, `dropped`, `running`, `exit_code?`, `ended_by?` |
  | `resize` | `owner`, `e`, `session`, `rows`, `cols` | `status`, `ended_by?` |
  | `packs_hold` | `owner`, `e`, `program`, `home_id?`, `key`, `mode`, `lifetime`, `digest` | `state`, `digest?` |
  | `packs_put` | the hold's members, `seq`, `last`, `part` | `state`, `digest?` |

  An `open` starts the program's `command` with `argv` appended as its
  arguments, or answers the process its lifetime already has ("Opening a
  session"): the administrator allowed the program, and its arguments
  shape only what runs inside its box. `home_id` names the kept home the process runs in (`home_id_pattern/0`),
  present for a program whose home is kept and absent for any other. An
  open in mode `terminal` names the terminal's `rows` and `cols`, each 1
  to `max_pty_size/0`, and starts the process on a pseudo-terminal of that
  size, its `TERM` `terminal_type/0` unless the program's environment names
  its own; one in mode `run` names neither and is given no default `TERM`.
  A resumed open leaves the size as it is.

  ### Opening a session

  Past its owner ("The listener"), an open is refused, in order: a
  program the owner does not define, `unknown_program`; a `home_id` for a
  scratch program or none for a kept one, or `packs` for a program that
  loads none, `bad_request`; an open of an athanor whose disk is being
  removed, `unavailable`; a failed key ("Crashes"), `program_failed`. An
  open of the lifetime whose process runs is answered `resumed: true`,
  starting nothing, and one of the lifetime still starting waits for that
  start and is answered `resumed: true` once it succeeded, its refusal
  otherwise. A lifetime over is `lifetime_over` ("A lifetime").

  A key runs one process at a time. An open that would start a process
  while a process of the same row and session key `(program, home_id,
  key, mode)` may still run, another lifetime's, of this owner version or
  of one it replaced, is held, holding nothing, until nothing of that
  process is left; it is then opened again from the start and meets every
  refusal an open meets. Its whole wait, however often it is held again,
  is `close_wait_ms/0` from its arrival, past which it is refused
  `unavailable`, and a caller that leaves withdraws it. So a program
  started again under its key starts only after the last write of the
  process before it.

  Then a kept home over its cap ("Kept homes") is `home_over_cap`, and
  one whose change runs `unavailable`. An owner holds at most
  `max_sessions/0` sessions, running or ended: a new one forgets the
  oldest ended one whose process is gone, whose later messages are
  `unknown_session`, and with none such is refused `capacity` without
  `held`.

  A session admitted is given, in order:
  - its place: the keeper's place (`Prima.KeeperProtocol`, "Places") of
    kind `program`, or `terminal` for a terminal session, of the owner's
    athanor and row, named by the session's id, with the athanor's
    ceiling where the sync named one (at most the keeper's
    `max_athanor_bytes`). A place refused for room (`no_memory`) is
    `capacity` with the keeper's `held`; any other is `unavailable`;
  - a kept program's home, made on its athanor's disk where it is not,
    and a scratch session's uid of the pool `backends` (`capacity`
    without `held` where none is free, `unavailable` where the keeper
    does not answer);
  - its spawn in the pool `backends`, in its place, with the argv
    `["/bin/sh", "-c", "<command> \"$@\"", "sh" | argv]`, the
    program's opened environment, `TERM` `terminal_type/0` for a terminal
    whose environment names none, a kept program's `home` and
    `home_max_bytes`, a terminal's `pty` of its open's size, the
    program's `hosts`, and for an open naming `packs` the person's
    `packs` (`athanor` and `digest`).

  The open is answered `resumed: false` once the keeper made the spawn,
  or refused as the keeper refused it: `home_over_cap`, `capacity`,
  `hosts_unresolved` and `guard_unavailable` as they are, any other
  keeper code `unavailable`. A refused place or spawn leaves nothing held
  and is no crash.

  A program that loads packs (its sync's `packs`) has its person's packs
  as a folder of its sessions' space, read only, at `/run/cyfr/scrolls`,
  which the keeper holds one copy of for each set digest
  (`Prima.KeeperProtocol`, "Packs"). Before its open, its holder sends
  `packs_hold`, naming the lifetime it will open and the set's `digest`
  (`sha256:` and 64 lowercase hex digits): `state` `held` says the keeper
  holds the copy its `digest` names complete, now for that lifetime, and
  `missing` that it holds none of the one asked for. On `missing` it
  sends the copy's stream in `packs_put`s, `seq` from 0 by one up to the
  keeper's `max_pack_seq`, `last` on the final one, each `part` standard
  base64 of at most `max_pack_part_bytes` bytes, one keeper line's part,
  so a `seq` means one thing on both wires: each answered `taken`, the
  last `held`. Its `open` then names as `packs` the `digest` that `held`
  named. A `held` answer always names its `digest`, and `missing` and
  `taken` name none. It is the one asked for, but for a hold of a
  lifetime whose session lives, starting or running: that is held at the
  generation the session's open named, which it keeps while it runs,
  whatever the hold asked, and the open is resumed; the packs as they
  stand reach the next lifetime. Neither spends anything of the
  lifetime: no admission, slot or home. A hold, a put or an open naming
  `packs` for a program that loads none is refused `bad_request`, a hold
  of a lifetime over, and a put of one whose process started or that is
  over, `lifetime_over`, a put whose stream the keeper does not take
  `packs_refused`, a put's first part while another put of the person's
  is under way `packs_busy`, which its holder meets by holding again, and
  a service whose keeper keeps no homes refuses them `unavailable`.

  `send` and `recv` speak to a `run` session; `input`, `output` and
  `resize` to a `terminal` one; a message naming a session of the other
  mode is refused `bad_request`. In mode `run` a line is at most
  `max_line_bytes/0` bytes, and a process that writes a longer one is
  killed. In mode `terminal`, `bytes` is standard base64 (RFC 4648 with
  padding) of 1 to `max_chunk_bytes/0` bytes, written to the terminal as
  they are; what the process writes is buffered in chunks of at most
  `max_chunk_bytes/0` bytes, answered in the same base64, and `resize`
  sets the terminal's size, which the process is signalled
  (`SIGWINCH`).

  The buffer keeps every line or chunk until a later `recv` or `output`
  names an `after` at or above its sequence number, and at most
  `max_buffer_bytes/0` bytes, each charged its bytes and
  `line_charge_bytes/0` of framing, and at most `max_buffer_lines/0` of
  them: past either the oldest are dropped and counted, and an answer
  says in `dropped` how many between its `after` and its first were
  dropped; what all sessions buffer together is bounded too ("The
  buffer"). A `recv` or
  `output` waits up to `max_wait_ms` (at most `max_recv_wait_ms/0`) for
  one past `after` or the process's end, and within the same wait for the
  service's room to answer them, since what it answers at once is bounded
  over all its answers too: given no room by the end of the wait, it
  answers no lines or chunks, with `dropped`, `running` and `exit_code` as
  they stand, and the same `after` reads them later. It is idempotent: a
  lost answer is replayed by the same `after`. A session
  whose process ended answers `running: false` on every later `recv` or
  `output`, with `exit_code` when its process exited of its own accord
  with a status (absent for one ended by a signal, by a close, by idle or
  by its owners), and its lifetime is over: the key's next process is
  another lifetime's, which an owner that speaks a protocol over a session
  starts afresh. A `send`, `input` or `resize` to an ended session answers `status`
  `ended`, and one to a running session `running`. Every answer that says
  a session ended (`running: false`, `status: ended`) carries `ended_by`
  when memory ended its process, by the cause the keeper read from the
  kernel's counts: `cap` its own bound, `machine` a limit above it,
  `either` one of the two where the counts cannot say which. The service
  keeps the cause for every later answer of that session, its process
  gone or not; a session a close, idle or its owners ended before any
  kill was known carries none. A session's idle period
  is the owner's `idle_ms`: a session that no message reached within it is
  ended. A `recv` or an `output` counts as a use when it is asked, not
  while it waits.

  ### The buffer

  In mode `run` the process's stdout is split on `\\n`; a line's trailing
  `\\r`s are dropped, its bytes that are not UTF-8 are replaced, each
  maximal invalid subpart with one U+FFFD (`String.replace_invalid/1`),
  and it is masked (`mask/2`) as it is buffered, so what is buffered is
  what is answered. A line is bounded twice by `max_line_bytes/0`: as
  written, its `\\r`s counted, whether its newline has come or not, so
  the bound holds whatever the writes' pieces; and as answered, made text
  and masked, since every reader of a `recv` holds a line's text to that
  bound and the buffer keeps no line an answer could not carry. A line
  past either kills the process (`SIGKILL`); the lines before it stay.
  The part with no newline left once the process is gone is a line of its
  own, under the same bounds. In mode
  `terminal` what the process writes passes through the session's masker
  (`masker/1`) and is buffered as it comes, in chunks of at most
  `max_chunk_bytes/0` bytes; what the masker holds once the process is
  gone is buffered as `mask_end/1` answers it.

  Each line or chunk is numbered from 1 and charged its bytes and
  `line_charge_bytes/0`. What it costs an answer is its text as JSON
  writes it, quotes included, or its bytes in base64, and 32 bytes more.
  An answer takes, of the entries past its `after`, the first whatever it
  costs, so a reader always goes on, then each next one whose cost fits
  the answer's bound with those before it; it asks the answering count
  for their whole cost, and answers them once it is granted, or none
  where no room comes within its wait (the same `after` reads them later).

  What every session buffers, and the stderr each keeps, is held in the
  backends role's one count of unread output, bounded
  (`Prima.LocusRoles`, the role's `unread`): past it, the session holding
  most, among equals the one whose write passed the bound, drops its
  oldest lines or chunks, counted in `dropped`, until it holds its holding
  less the excess, and with none left drops the stderr it keeps whole,
  never cutting it to an end a credential could be split at.

  A session keeps the last `stderr_tail_bytes/0` bytes of its process's
  stderr and `stderr_tail_slack_bytes/0` more. A status's `stderr_tail` is
  those bytes masked whole (`mask/2`); then, where the process wrote more
  than is kept, so the kept bytes may begin within a credential that
  masking cannot see whole, without the masked text's first bytes, as
  many as the larger of `stderr_tail_slack_bytes/0` and the longest value
  masked times ten over eight, rounded up (no environment value is bounded
  at the slack: the keeper takes one of up to its `max_value_bytes`; a
  credential begun before the kept bytes leaves at most its length less a
  byte, and masking the values inside that part, each at least eight
  bytes and replaced by the ten of `[REDACTED]` ("Masking"), grows it by
  at most ten over eight); then cut to their
  last `stderr_tail_bytes/0` and made text, bytes that are not UTF-8
  replaced. A stream kept whole loses nothing from its front, and its
  tail is still cut to `stderr_tail_bytes/0`. The
  bytes kept are those last bytes, at most the two bounds together; a
  status's `stderr_bytes` is every byte the process wrote to stderr, kept
  or not.

  ## Crashes

  A crash is a session's process that ran and ended by itself with a
  status other than 0 or by a signal, a kill for memory among them, or
  that wrote a line past `max_line_bytes/0`. Nothing else is: a place or a
  spawn the keeper refused, and a process the service ended (a close,
  idle, its owner retired, its home reset or retired, its disk removed,
  its relay not attached or lost), blame no program.

  A crash counts against its row's session key `(program, home_id, key,
  mode)` within `crash_window_ms/0`. The key's next spawn waits, from the
  last crash, `restart_backoff_ms/0`'s wait for that many crashes (its
  last past its end), and its open waits with it. The `max_crashes/0`-th
  fails the key: its opens are refused `program_failed` until a sync at a
  new version. One key's crashes never fail another's. A status reports a
  program `failed` while any of its keys is, `restarts` its crashes since
  its sync, and `error` the last one, masked: `exited code=<code>
  signal=<signal>`, each `null` where absent, or `line too long`.

  ## Kept homes

  A kept home with a cap (`home_max_bytes`) is measured by the keeper
  before each of its sessions' processes starts and while one runs, at no
  cadence this wire fixes. A home at or past its cap has every session in
  it ended and is over its cap (`over_cap`), refusing every open of it
  `home_over_cap` until a `home` reset or its disk's removal. A measure
  the keeper cannot take leaves the home's last measure standing; a home
  never measured is not over its cap, and the keeper's own check at a
  spawn refuses one that is (`home_over_cap`). A status's `home_bytes` is
  the program's homes' last measures. A session whose home the keeper's
  list no longer shows is ended. An answer of the keeper applies only to
  the home as it was asked: a measure to a home not reset, retired or
  removed since.

  A kept home's id belongs, in each boot of the service, to the athanor
  that first named it in an `open` or a `home` message, until the home is
  retired, its disk removed, or the keeper refused to make it for that
  athanor. A `home` message naming it under another athanor meanwhile is
  refused `conflict`, asking the keeper nothing and changing nothing of
  the home or its sessions; an `open` naming it under another athanor is
  refused `bad_request`, as a `home_id` its program may not use, where an
  open meets a home over its cap ("Opening a session"), asking the keeper
  nothing, and so is an `open` whose home the keeper will not make for its
  athanor because another athanor's disk holds it. A `home` message
  naming a home the service has not made or found for its athanor in this
  boot has the keeper make it for that athanor first, which the keeper
  refuses, and the message is `conflict`, where another athanor's disk
  holds it.

  ## A lifetime

  A lifetime is one use of a key: one process, from its open to the
  release of what it held (the service's own lifetime is its boot, and is
  another thing). Its identity is the text `lifetime` carries
  (`new_lifetime/2`, `lt_<boot's tag>_<32 hexadecimal digits>`) together
  with the athanor, row, generation and epoch that sign for it and its
  `(program, home_id, key, mode)`, fixed before its open is sent.

  A lifetime belongs to one boot of the service: its tag is the first 32
  hexadecimal digits of the SHA-256 of the boot it was minted for
  (`lifetime_of?/2`), and is part of the identity. An
  open of a lifetime of another boot, or of one that was closed or ended
  in this one, is refused `lifetime_over`, as it is first asked, as it is
  asked again after a wait and as its process is about to start. No clock
  decides it: what was closed or ended stays so for the boot, and a caller
  that outlives a boot mints another lifetime.

  ## A close (`encode_close/1`, `read_close/1`)

  A close is no session message: it has a route of its own, names exactly
  `owner`, `e`, `program`, `home_id?`, `key`, `mode` and `lifetime`, and
  is signed as an invoke, under the key of the owner version that opened
  the lifetime and with the service's current boot. It asks nothing of
  that owner's standing, so a replaced, released or lapsed owner closes
  exactly the lifetime it names, and nothing of another lifetime's,
  version's, row's or athanor's. A lifetime of an earlier boot holds
  nothing at this one, since the keeper retires all a role held before
  it starts it again, and its close is answered `closed` at once.

  It ends that lifetime, whether its open has arrived or not: no open of
  it is admitted afterwards, those waiting are refused, those being
  prepared are refused once that work has settled, and its process is
  ended. It answers `{"status": "closed"}` (`encode_close_answer/1`,
  `read_close_answer/1`) once nothing of the lifetime is held, so `closed`
  means that its place is back and stays so. One whose place is not back
  within `close_wait_ms/0`, the stop grace (`stop_grace_ms/0`) and the
  release bound, `close_wait_ms/0` less the grace, together,
  is refused `unavailable`: the place stays held, and the same close sent
  again is answered `closed` once it is back.

  ## Refusals

  A refusal is answered at its code's HTTP status (`status/1`) as
  `{"version": 9, "error": <code>}` (`encode_refusal/1`), and a session's
  `capacity` for room with `held` beside them.

  ## Authentication

  One 32-byte service key (64 hexadecimal digits,
  `Prima.MacEnvelope.decode_root/1`) is shared by CYFR and the service.
  From it, over the label `cyfr-locus/v1/backends`, derive the **control
  key** (`<label>/control`), which signs control messages; the **seal
  key** (`<label>/seal`), which seals a sync's environment; and one
  **owner key** per athanor, server row, generation and epoch
  (`<label>/owner` and those four fields), which signs that owner's
  session messages and is the only key the owner holds. A signature is
  `Prima.MacEnvelope`'s with the label as its prefix, carried in the
  `x-cyfr-auth` header (`auth_header/0`); the header names the body's
  hash, so it verifies before the body is read (`verify_header/4`, then
  `verify_body/3`). The kinds are `control` (`generation`, `seq`,
  `cyfr_boot`, `boot`, `ts`) and `invoke` (`athanor`, `server`,
  `generation`, `epoch`, `boot`, `ts`, `nonce`), in that order, with
  `generation` written `gen` in the header; a session message and a close
  are signed as an `invoke`. A listener refuses, in order, `:unknown_version` (a
  version token other than `v1`, such as `v2`), `:malformed`,
  `:outside_window` (`ts` further than `window_ms/0` from its clock) and
  `:bad_mac`. Neither the builds key nor a header of the builds service
  verifies here. The fences — lifetime, sequence, owner version and nonce
  — are the service's, against state this module does not hold.

  ## Masking

  Everything an owner's programs produce that leaves the service is
  masked: each of the owner's credential values of at least eight bytes,
  whole and after a scheme prefix (`Bearer <token>`), is replaced with
  `[REDACTED]`, the values taken longest first by their bytes, those of
  equal length in the order given, so a value that holds another is
  masked whole. A `run` session's lines and a status's stderr tail pass
  through `mask/2`, line by line. A `terminal` session's bytes pass
  through one `masker/1` for the session's life (`mask_chunk/2`, then
  `mask_end/1`), which holds back the end of a chunk that begins a
  credential value until the bytes after it settle whether the value
  follows, so a value split across chunks is masked as one; what is held
  when the process ends is replaced whole. A prompt whose last bytes
  begin a credential value is therefore shown only once more bytes come.
  Only the variables `literal_env_names/0` names hold a literal value
  rather than a credential.
  """

  alias Prima.{KeeperProtocol, MacEnvelope, VaultRef}

  @version 9
  @domain MacEnvelope.domain()
  @service MacEnvelope.service(:backends)
  @label MacEnvelope.label(:backends)
  @auth_header MacEnvelope.auth_header()
  @boot_header "x-cyfr-boot"
  @window_ms Prima.BuilderProtocol.window_ms()
  @routes %{
    health: "/locus/v1/backends/health",
    control: "/locus/v1/backends/control",
    session: "/locus/v1/backends/session",
    close: "/locus/v1/backends/close"
  }

  # A control message is at most a sync of sixteen programs and its sealed
  # environment. A session body or answer is at most a buffer's worth of
  # lines escaped as JSON escapes them, which a line of control bytes can
  # grow up to six times, or of chunks in base64; a `recv` or an `output`
  # answers as many whole lines or chunks as fit.
  @max_control_bytes 1_048_576
  @max_line_bytes 1_048_576
  @max_chunk_bytes 65_536
  @max_buffer_bytes 8_388_608
  @max_buffer_lines 65_536
  @line_charge_bytes 32
  @max_session_bytes 16_777_216
  @max_recv_wait_ms 30_000
  @close_wait_ms 17_000
  # What every process the service ends (a close, idle, its owner retired
  # or lapsed, its home changed, its disk removed) has between being asked
  # to stop and being killed; the rest of the close's wait is the release
  # bound.
  @stop_grace_ms 2_000
  # Holds a removal's two steps in the service: its sessions' stops, within
  # the close's wait, then the keeper's answer, whose barrier and
  # retirement have no bound of their own.
  @remove_disk_wait_ms 180_000
  @max_status_owners 64
  # A put's part is one keeper line's (`Prima.KeeperProtocol`), so a part's
  # seq means one thing on both wires.
  @max_pack_part_bytes KeeperProtocol.request_bounds().max_pack_part_bytes
  @max_pack_seq KeeperProtocol.request_bounds().max_pack_seq
  @digest ~r/\Asha256:[0-9a-f]{64}\z/
  @max_status_answer_bytes @max_control_bytes
  @max_programs 16
  @max_sessions 16
  @max_argv 64
  @max_key_bytes 128
  @max_command_bytes 4_096
  @max_nonces 8_192
  @nonce_window_ms @window_ms
  @stderr_tail_bytes 65_536
  @stderr_tail_slack_bytes 4_096
  @restart_backoff_ms [1_000, 2_000, 4_000, 8_000, 16_000]
  @crash_window_ms 600_000
  @max_crashes 5
  @max_lease_ms 60_000
  @max_idle_ms 86_400_000
  @literal_env_names ~w(NODE_ENV LOG_LEVEL TZ LANG LC_ALL NO_COLOR DEBUG)

  @bounds %{
    max_control_bytes: @max_control_bytes,
    max_line_bytes: @max_line_bytes,
    max_chunk_bytes: @max_chunk_bytes,
    max_pty_size: KeeperProtocol.max_pty_size(),
    max_buffer_bytes: @max_buffer_bytes,
    max_buffer_lines: @max_buffer_lines,
    line_charge_bytes: @line_charge_bytes,
    max_session_bytes: @max_session_bytes,
    max_recv_wait_ms: @max_recv_wait_ms,
    close_wait_ms: @close_wait_ms,
    stop_grace_ms: @stop_grace_ms,
    remove_disk_wait_ms: @remove_disk_wait_ms,
    max_status_owners: @max_status_owners,
    max_status_answer_bytes: @max_status_answer_bytes,
    max_pack_part_bytes: @max_pack_part_bytes,
    max_programs: @max_programs,
    max_sessions: @max_sessions,
    max_argv: @max_argv,
    max_key_bytes: @max_key_bytes,
    max_command_bytes: @max_command_bytes,
    max_nonces: @max_nonces,
    nonce_window_ms: @nonce_window_ms,
    stderr_tail_bytes: @stderr_tail_bytes,
    stderr_tail_slack_bytes: @stderr_tail_slack_bytes,
    restart_backoff_ms: @restart_backoff_ms,
    crash_window_ms: @crash_window_ms,
    max_crashes: @max_crashes,
    max_lease_ms: @max_lease_ms,
    max_idle_ms: @max_idle_ms,
    literal_env_names: @literal_env_names
  }

  @statuses %{
    unauthorized: 401,
    stale_boot: 409,
    stale_control: 409,
    stale_epoch: 409,
    conflict: 409,
    lapsed: 409,
    epoch_ahead: 409,
    unknown_owner: 409,
    unknown_program: 409,
    unknown_session: 409,
    lifetime_over: 409,
    program_failed: 409,
    home_over_cap: 409,
    hosts_unresolved: 409,
    packs_refused: 409,
    packs_busy: 409,
    replay: 409,
    capacity: 409,
    status_too_large: 409,
    version: 409,
    bad_request: 400,
    too_many_owners: 400,
    too_large: 413,
    unavailable: 503,
    guard_unavailable: 503,
    nonce_cache_full: 503,
    internal: 500
  }
  @classes Map.keys(@statuses) |> Enum.sort()

  @control_types [
    :hello,
    :reconcile,
    :sync,
    :renew,
    :release,
    :status,
    :home,
    :homes,
    :remove_disk
  ]
  @session_types [:open, :send, :recv, :input, :output, :resize, :packs_hold, :packs_put]
  @run_types [:send, :recv]
  @terminal_types [:input, :output, :resize]
  @owner_states [:running, :draining]
  @program_statuses [:idle, :running, :failed]
  @homes [:scratch, :kept]
  @modes [:run, :terminal]
  @home_ops [:reset, :retire]
  @home_states [:empty, :absent]
  @disk_states [:removed, :removing]

  @control_fields %{
    hello: ~w(version type g cyfr_boot),
    reconcile: ~w(version type keep),
    sync: ~w(version type owner e lease_ms idle_ms programs sealed),
    renew: ~w(version type lease_ms owners),
    release: ~w(version type owners),
    status: ~w(version type owners),
    home: ~w(version type op athanor home_id),
    homes: ~w(version type),
    remove_disk: ~w(version type athanor)
  }
  @control_optional %{sync: ~w(athanor_memory_bytes)}
  @answer_fields %{
    hello: ~w(version boot pool),
    reconcile: ~w(version released),
    sync: ~w(version status programs),
    renew: ~w(version renewed unknown),
    release: ~w(version released),
    status: ~w(version owners),
    home: ~w(version home_id state),
    homes: ~w(version homes),
    remove_disk: ~w(version athanor state)
  }
  @session_fields %{
    open: ~w(version type owner e program key mode lifetime argv),
    send: ~w(version type owner e session lines),
    recv: ~w(version type owner e session after max_wait_ms),
    input: ~w(version type owner e session bytes),
    output: ~w(version type owner e session after max_wait_ms),
    resize: ~w(version type owner e session rows cols),
    packs_hold: ~w(version type owner e program key mode lifetime digest),
    packs_put: ~w(version type owner e program key mode lifetime digest seq last part)
  }
  @close_fields ~w(version owner e program key mode lifetime)
  @close_optional ~w(home_id)
  @session_answer_fields %{
    open: ~w(version status session resumed),
    send: ~w(version status),
    recv: ~w(version lines dropped running),
    input: ~w(version status),
    output: ~w(version chunks dropped running),
    resize: ~w(version status),
    packs_hold: ~w(version state),
    packs_put: ~w(version state)
  }
  @close_answer_fields ~w(version status)
  @session_optional %{
    open: ~w(home_id rows cols packs),
    packs_hold: ~w(home_id),
    packs_put: ~w(home_id)
  }
  @session_answer_optional %{
    send: ~w(ended_by),
    recv: ~w(exit_code ended_by),
    input: ~w(ended_by),
    output: ~w(exit_code ended_by),
    resize: ~w(ended_by),
    packs_hold: ~w(digest),
    packs_put: ~w(digest)
  }
  @program_fields ~w(name command env_names home)
  @program_optional ~w(home_max_bytes hosts packs)
  @program_report_fields ~w(name status restarts home over_cap sessions)
  @program_report_optional ~w(error stderr_tail stderr_bytes home_bytes)
  @program_name ~r/\A[a-z0-9][a-z0-9-]{0,31}\z/
  @home_id ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
  @session_id ~r/\Ass_[0-9a-f]{32}\z/
  @lifetime_text ~r/\Alt_[0-9a-f]{32}_[0-9a-f]{32}\z/
  @key_text ~r/\A[A-Za-z0-9][A-Za-z0-9._:@-]*\z/
  @env_name ~r/\A[A-Z_][A-Z0-9_]{0,63}\z/

  @min_masked_bytes 8
  @mask_marker "[REDACTED]"

  @owner_fields [athanor: :string, server: :string, generation: :integer, epoch: :integer]
  @seal_fields @owner_fields ++ [boot: :string]
  @header_names %{generation: "gen"}

  @envelopes %{
    invoke: %MacEnvelope{
      prefix: @label,
      kind: "invoke",
      fields: @owner_fields ++ [boot: :string, ts: :integer, nonce: :string],
      header_names: @header_names
    },
    control: %MacEnvelope{
      prefix: @label,
      kind: "control",
      fields: [
        generation: :integer,
        seq: :integer,
        cyfr_boot: :string,
        boot: :string,
        ts: :integer
      ],
      header_names: @header_names
    }
  }

  @type operation :: :health | :control | :session | :close
  @type kind :: :invoke | :control
  @type control_type ::
          :hello
          | :reconcile
          | :sync
          | :renew
          | :release
          | :status
          | :home
          | :homes
          | :remove_disk
  @type session_type ::
          :open | :send | :recv | :input | :output | :resize | :packs_hold | :packs_put
  @type owner_state :: :running | :draining
  @type program_status :: :idle | :running | :failed
  @type home :: :scratch | :kept
  @type mode :: :run | :terminal
  @type home_op :: :reset | :retire
  @type disk_state :: :removed | :removing
  @type session_status :: :running | :ended

  @typedoc "What ended a session's process for memory (moduledoc, \"Session messages\")."
  @type ended_by :: :cap | :machine | :either
  @type home_state :: :empty | :absent

  @typedoc "The owner a key or a sealed environment is bound to."
  @type owner :: %{
          athanor: String.t(),
          server: String.t(),
          generation: pos_integer(),
          epoch: pos_integer()
        }

  @typedoc "An invoke header's fields: the owner's, the service lifetime, the timestamp in ms and a nonce."
  @type invoke :: %{
          athanor: String.t(),
          server: String.t(),
          generation: pos_integer(),
          epoch: pos_integer(),
          boot: String.t(),
          ts: non_neg_integer(),
          nonce: String.t()
        }

  @typedoc "A control header's fields: generation, sequence, both lifetimes and the timestamp in ms."
  @type control :: %{
          generation: pos_integer(),
          seq: non_neg_integer(),
          cyfr_boot: String.t(),
          boot: String.t(),
          ts: non_neg_integer()
        }

  @typedoc "An owner as a message names it."
  @type owner_ref :: %{athanor: String.t(), server: String.t()}

  @typedoc "An owner at one epoch, as a message names it."
  @type owner_epoch :: %{athanor: String.t(), server: String.t(), e: pos_integer()}

  @typedoc "An owner at one generation and epoch, as an answer names it."
  @type owner_version :: %{
          athanor: String.t(),
          server: String.t(),
          g: pos_integer(),
          e: pos_integer()
        }

  @typedoc "One program a sync defines."
  @type program :: %{
          name: String.t(),
          command: String.t(),
          env_names: [String.t()],
          home: home(),
          home_max_bytes: pos_integer() | nil,
          hosts: [String.t(), ...] | nil,
          packs: boolean()
        }

  @typedoc "A control message by its `type`."
  @type control_message ::
          %{type: :hello, g: pos_integer(), cyfr_boot: String.t()}
          | %{type: :reconcile, keep: [owner_epoch()]}
          | %{
              type: :sync,
              owner: owner_ref(),
              athanor_memory_bytes: pos_integer() | nil,
              e: pos_integer(),
              lease_ms: pos_integer(),
              idle_ms: pos_integer(),
              programs: [program()],
              sealed: String.t()
            }
          | %{type: :renew, lease_ms: pos_integer(), owners: [owner_epoch()]}
          | %{type: :release, owners: [owner_epoch()]}
          | %{type: :status, owners: [owner_ref()]}
          | %{type: :home, op: home_op(), athanor: String.t(), home_id: String.t()}
          | %{type: :homes}
          | %{type: :remove_disk, athanor: String.t()}

  @typedoc "A program as a status answer reports it."
  @type program_report :: %{
          name: String.t(),
          status: program_status(),
          restarts: non_neg_integer(),
          error: String.t() | nil,
          stderr_tail: String.t() | nil,
          stderr_bytes: non_neg_integer() | nil,
          home: home(),
          home_bytes: non_neg_integer() | nil,
          over_cap: boolean(),
          sessions: non_neg_integer()
        }

  @typedoc "An owner as a status answer reports it."
  @type owner_report :: %{
          athanor: String.t(),
          server: String.t(),
          g: pos_integer(),
          e: pos_integer(),
          state: owner_state(),
          lease_ms_left: non_neg_integer(),
          programs: [program_report()]
        }

  @typedoc "A control answer, by the type of the message it answers."
  @type answer ::
          %{
            boot: String.t(),
            pool: %{size: non_neg_integer(), free: non_neg_integer()}
          }
          | %{released: [owner_version()]}
          | %{status: owner_state(), programs: [%{name: String.t(), status: program_status()}]}
          | %{
              renewed: [
                %{athanor: String.t(), server: String.t(), e: pos_integer(), state: owner_state()}
              ],
              unknown: [owner_epoch()]
            }
          | %{owners: [owner_report()]}
          | %{home_id: String.t(), state: home_state()}
          | %{homes: [String.t()]}
          | %{athanor: String.t(), state: disk_state()}

  @typedoc "A session message by its `type`."
  @type session_message ::
          %{
            type: :open,
            owner: owner_ref(),
            e: pos_integer(),
            program: String.t(),
            home_id: String.t() | nil,
            key: String.t(),
            mode: mode(),
            lifetime: lifetime(),
            argv: [String.t()],
            rows: pos_integer() | nil,
            cols: pos_integer() | nil,
            packs: String.t() | nil
          }
          | %{
              type: :send,
              owner: owner_ref(),
              e: pos_integer(),
              session: String.t(),
              lines: [String.t()]
            }
          | %{
              type: :recv,
              owner: owner_ref(),
              e: pos_integer(),
              session: String.t(),
              after: non_neg_integer(),
              max_wait_ms: non_neg_integer()
            }
          | %{
              type: :input,
              owner: owner_ref(),
              e: pos_integer(),
              session: String.t(),
              bytes: binary()
            }
          | %{
              type: :output,
              owner: owner_ref(),
              e: pos_integer(),
              session: String.t(),
              after: non_neg_integer(),
              max_wait_ms: non_neg_integer()
            }
          | %{
              type: :resize,
              owner: owner_ref(),
              e: pos_integer(),
              session: String.t(),
              rows: pos_integer(),
              cols: pos_integer()
            }
          | %{
              required(:type) => :packs_hold | :packs_put,
              required(:owner) => owner_ref(),
              required(:e) => pos_integer(),
              required(:program) => String.t(),
              required(:home_id) => String.t() | nil,
              required(:key) => String.t(),
              required(:mode) => mode(),
              required(:lifetime) => lifetime(),
              required(:digest) => String.t(),
              optional(:seq) => non_neg_integer(),
              optional(:last) => boolean(),
              optional(:part) => binary()
            }

  @typedoc "A lifetime's text (`new_lifetime/2`), the tag of the service's boot in it."
  @type lifetime :: String.t()

  @typedoc "A close: the lifetime, its key, and the owner and epoch that opened it."
  @type close_message :: %{
          owner: owner_ref(),
          e: pos_integer(),
          program: String.t(),
          home_id: String.t() | nil,
          key: String.t(),
          mode: mode(),
          lifetime: lifetime()
        }

  @typedoc "One buffered line, by its sequence number."
  @type line :: %{seq: pos_integer(), text: String.t()}

  @typedoc "One buffered chunk of a terminal's bytes, by its sequence number."
  @type chunk :: %{seq: pos_integer(), bytes: binary()}

  @typedoc "A session answer, by the type of the message it answers."
  @type session_answer ::
          %{status: :running, session: String.t(), resumed: boolean()}
          | %{status: session_status(), ended_by: ended_by() | nil}
          | %{
              lines: [line()],
              dropped: non_neg_integer(),
              running: boolean(),
              exit_code: 0..255 | nil,
              ended_by: ended_by() | nil
            }
          | %{
              chunks: [chunk()],
              dropped: non_neg_integer(),
              running: boolean(),
              exit_code: 0..255 | nil,
              ended_by: ended_by() | nil
            }
          | %{state: :held, digest: String.t()}
          | %{state: :missing | :taken}

  @type code ::
          :unauthorized
          | :stale_boot
          | :stale_control
          | :stale_epoch
          | :conflict
          | :lapsed
          | :epoch_ahead
          | :unknown_owner
          | :unknown_program
          | :unknown_session
          | :lifetime_over
          | :program_failed
          | :home_over_cap
          | :hosts_unresolved
          | :packs_refused
          | :packs_busy
          | :replay
          | :capacity
          | :status_too_large
          | :version
          | :bad_request
          | :too_many_owners
          | :too_large
          | :unavailable
          | :guard_unavailable
          | :nonce_cache_full
          | :internal

  @typedoc """
  A refusal: its code; for a body at another protocol version, the
  version this end speaks and the one presented (`nil` for none), answered
  as `version`; or a session the pool found no room for, answered
  `capacity` with what holds the pool.
  """
  @type refusal ::
          code()
          | {:protocol_mismatch, pos_integer(), pos_integer() | nil}
          | {:capacity, Prima.LocusPool.held()}

  @typedoc """
  Why a body does not read: not a JSON object; another protocol version (or
  none); a type that is none; a member the shape does not have, lacks or
  does not accept (named by its path, `programs[1].command`); a bound
  passed (what, the size seen, the bound); a period past its bound; a
  program or variable named twice; a command naming a vault reference; a
  reserved variable.
  """
  @type read_error ::
          :not_json
          | {:version, term()}
          | {:unknown_type, term()}
          | {:unknown_field, String.t()}
          | {:missing_field, String.t()}
          | {:invalid_field, String.t()}
          | {:too_large,
             :control
             | :answer
             | :status_answer
             | :session
             | :command
             | :line
             | :chunk
             | :part, non_neg_integer(), pos_integer()}
          | {:too_many, :owners | :programs | :argv, non_neg_integer(), pos_integer()}
          | {:out_of_range, String.t(), integer(), pos_integer()}
          | {:duplicate, String.t()}
          | {:vault_reference, String.t()}
          | {:reserved_env_name, String.t()}

  @type auth_refusal :: :unknown_version | :malformed | :outside_window | :bad_mac

  @typedoc "The hex SHA-256 a verified header names as its body's."
  @type body_hash :: String.t()

  # ————— the protocol as data —————

  @doc "The protocol this release speaks, carried in every body and answer."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The MAC domain every Locus service signs under."
  @spec domain() :: String.t()
  def domain, do: @domain

  @doc "This service's name within the domain."
  @spec service() :: String.t()
  def service, do: @service

  @doc "This service's label: the domain and the service."
  @spec label() :: String.t()
  def label, do: @label

  @doc "The HTTP header a request's signature travels in, lowercase."
  @spec auth_header() :: String.t()
  def auth_header, do: @auth_header

  @doc "The HTTP header every answer names the service's lifetime in, lowercase."
  @spec boot_header() :: String.t()
  def boot_header, do: @boot_header

  @doc "How far a header's `ts` may be from the verifier's clock, in milliseconds, either side."
  @spec window_ms() :: pos_integer()
  def window_ms, do: @window_ms

  @doc "The route an operation is posted to."
  @spec route(operation()) :: String.t()
  def route(operation) when is_map_key(@routes, operation), do: Map.fetch!(@routes, operation)

  @doc "Every route by operation."
  @spec routes() :: %{operation() => String.t()}
  def routes, do: @routes

  @doc "The operation a path names, or `:error` for a path that is no route."
  @spec operation(String.t()) :: {:ok, operation()} | :error
  def operation(path) when is_binary(path) do
    case Enum.find(@routes, fn {_operation, route} -> route == path end) do
      {operation, _route} -> {:ok, operation}
      nil -> :error
    end
  end

  @doc "The HTTP status a refusal is answered at."
  @spec status(refusal()) :: pos_integer()
  def status(refusal), do: Map.fetch!(@statuses, code(refusal))

  @doc "The code a refusal travels as."
  @spec code(refusal()) :: code()
  def code({:protocol_mismatch, _ours, _presented}), do: :version
  def code({:capacity, _held}), do: :capacity
  def code(code) when is_map_key(@statuses, code), do: code

  @doc "Every refusal code, sorted."
  @spec classes() :: [code()]
  def classes, do: @classes

  @doc "The control message types."
  @spec control_types() :: [control_type()]
  def control_types, do: @control_types

  @doc "The session message types."
  @spec session_types() :: [session_type()]
  def session_types, do: @session_types

  @doc "What a status reports a program as: `idle`, `running` or `failed`."
  @spec program_statuses() :: [program_status()]
  def program_statuses, do: @program_statuses

  @doc "A program's home modes: `scratch`, scrubbed at retirement, and `kept`."
  @spec homes() :: [home()]
  def homes, do: @homes

  @doc "An open's modes: `run`, in lines, and `terminal`, in bytes on a pseudo-terminal."
  @spec modes() :: [mode()]
  def modes, do: @modes

  @doc "The form a kept home's id takes: its program row's id."
  @spec home_id_pattern() :: Regex.t()
  def home_id_pattern, do: @home_id

  @doc "Whether `id` is a kept home's id."
  @spec home_id?(term()) :: boolean()
  def home_id?(id), do: is_binary(id) and Regex.match?(@home_id, id)

  @doc "Every bound of the wire by name."
  @spec bounds() :: %{atom() => pos_integer() | [pos_integer()] | [String.t()]}
  def bounds, do: @bounds

  @doc "The bytes a control body or a control answer may be."
  @spec max_control_bytes() :: pos_integer()
  def max_control_bytes, do: @max_control_bytes

  @doc "The bytes one line of a session may be, its newline excluded."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @doc "The most bytes one `input` writes or one buffered chunk of a terminal holds."
  @spec max_chunk_bytes() :: pos_integer()
  def max_chunk_bytes, do: @max_chunk_bytes

  @doc "The most one `packs_put` part carries, a keeper line's part (`Prima.KeeperProtocol`)."
  @spec max_pack_part_bytes() :: pos_integer()
  def max_pack_part_bytes, do: @max_pack_part_bytes

  @doc "The most rows or columns a terminal has (`Prima.KeeperProtocol`'s bound)."
  @spec max_pty_size() :: pos_integer()
  def max_pty_size, do: KeeperProtocol.max_pty_size()

  @doc """
  How long a close waits for a session's place to come back: the stop
  grace and the release bound together.
  """
  @spec close_wait_ms() :: pos_integer()
  def close_wait_ms, do: @close_wait_ms

  @doc """
  The stop grace: how long a process the service ends is given between
  being asked to stop (`SIGTERM`) and being killed, for a close, idle, its
  owner retired or lapsed, its home reset or retired and its disk removed.
  A relay lost or not attached is ended with none.
  """
  @spec stop_grace_ms() :: pos_integer()
  def stop_grace_ms, do: @stop_grace_ms

  @doc """
  How long the service may take to answer a `remove_disk`: past it, it
  answers `unavailable`, the removal's outcome unknown.
  """
  @spec remove_disk_wait_ms() :: pos_integer()
  def remove_disk_wait_ms, do: @remove_disk_wait_ms

  @doc """
  A lifetime's text, of the service's `boot` and told from every other by
  `random`, 16 bytes its caller drew.
  """
  @spec new_lifetime(String.t(), <<_::128>>) :: lifetime()
  def new_lifetime(boot, <<random::binary-size(16)>>) when is_binary(boot),
    do: "lt_" <> boot_tag(boot) <> "_" <> Base.encode16(random, case: :lower)

  @doc "Whether `text` reads as a lifetime's."
  @spec lifetime?(term()) :: boolean()
  def lifetime?(text), do: is_binary(text) and Regex.match?(@lifetime_text, text)

  @doc "Whether `lifetime` was minted for the service's `boot`; of no known boot, none was."
  @spec lifetime_of?(lifetime(), String.t() | nil) :: boolean()
  def lifetime_of?(_lifetime, nil), do: false

  def lifetime_of?(lifetime, boot),
    do: String.starts_with?(lifetime, "lt_" <> boot_tag(boot) <> "_")

  defp boot_tag(boot), do: binary_part(Prima.Digest.sha256_hex(boot), 0, 32)

  @doc "The session message types each mode takes beside `open`."
  @spec mode_types(mode()) :: [session_type()]
  def mode_types(:run), do: @run_types
  def mode_types(:terminal), do: @terminal_types

  @doc "The bytes of lines a session's buffer holds before it drops the oldest."
  @spec max_buffer_bytes() :: pos_integer()
  def max_buffer_bytes, do: @max_buffer_bytes

  @doc "The lines a session's buffer holds before it drops the oldest, whatever their bytes."
  @spec max_buffer_lines() :: pos_integer()
  def max_buffer_lines, do: @max_buffer_lines

  @doc "The bytes a buffered line is charged beyond its text: its sequence number and framing."
  @spec line_charge_bytes() :: pos_integer()
  def line_charge_bytes, do: @line_charge_bytes

  @doc "The bytes a session body or a session answer may be."
  @spec max_session_bytes() :: pos_integer()
  def max_session_bytes, do: @max_session_bytes

  @doc "The longest a `recv` may wait for a line, in milliseconds."
  @spec max_recv_wait_ms() :: pos_integer()
  def max_recv_wait_ms, do: @max_recv_wait_ms

  @doc "The owners one status may name."
  @spec max_status_owners() :: pos_integer()
  def max_status_owners, do: @max_status_owners

  @doc "The bytes a status answer may be, measured as it is sent."
  @spec max_status_answer_bytes() :: pos_integer()
  def max_status_answer_bytes, do: @max_status_answer_bytes

  @doc "The programs one sync may define."
  @spec max_programs() :: pos_integer()
  def max_programs, do: @max_programs

  @doc "The sessions one owner may hold at once, running or ended."
  @spec max_sessions() :: pos_integer()
  def max_sessions, do: @max_sessions

  @doc "The arguments one `open` may append to its program's command."
  @spec max_argv() :: pos_integer()
  def max_argv, do: @max_argv

  @doc "The bytes an `open`'s key may be."
  @spec max_key_bytes() :: pos_integer()
  def max_key_bytes, do: @max_key_bytes

  @doc "The bytes a program's command, or one argument of an `open`, may be."
  @spec max_command_bytes() :: pos_integer()
  def max_command_bytes, do: @max_command_bytes

  @doc """
  Whether `command` is a command an administrator may give a program: a
  string with text beyond whitespace, of at most `max_command_bytes/0`
  bytes, with no NUL byte and no `vault:` in any case, since every process
  on the service can read a command line, so a credential never goes in
  one. Refused `:not_a_string`, `:empty`, `:too_long`, `:nul` or
  `:vault_reference`. A program's command
  (`Opus.Programs.Definition`) is held to it.
  """
  @spec check_command(term()) ::
          :ok | {:error, :not_a_string | :empty | :too_long | :nul | :vault_reference}
  def check_command(command) when is_binary(command) do
    cond do
      String.trim(command) == "" -> {:error, :empty}
      byte_size(command) > @max_command_bytes -> {:error, :too_long}
      String.contains?(command, <<0>>) -> {:error, :nul}
      String.contains?(String.downcase(command), VaultRef.prefix()) -> {:error, :vault_reference}
      true -> :ok
    end
  end

  def check_command(_command), do: {:error, :not_a_string}

  @doc "The nonces one owner's replay cache holds."
  @spec max_nonces() :: pos_integer()
  def max_nonces, do: @max_nonces

  @doc "How long a nonce is held after its timestamp, in milliseconds: the header window."
  @spec nonce_window_ms() :: pos_integer()
  def nonce_window_ms, do: @nonce_window_ms

  @doc "The bytes of a program's stderr a status reports: its tail."
  @spec stderr_tail_bytes() :: pos_integer()
  def stderr_tail_bytes, do: @stderr_tail_bytes

  @doc "The raw stderr kept beyond the tail, so a credential split by the cut is masked before it is taken."
  @spec stderr_tail_slack_bytes() :: pos_integer()
  def stderr_tail_slack_bytes, do: @stderr_tail_slack_bytes

  @doc "The waits before each start of a program after a crash, in milliseconds."
  @spec restart_backoff_ms() :: [pos_integer()]
  def restart_backoff_ms, do: @restart_backoff_ms

  @doc "The period, in milliseconds, within which `max_crashes/0` crashes mark a program failed."
  @spec crash_window_ms() :: pos_integer()
  def crash_window_ms, do: @crash_window_ms

  @doc "The crashes within `crash_window_ms/0` that mark a program failed."
  @spec max_crashes() :: pos_integer()
  def max_crashes, do: @max_crashes

  @doc "The longest lease a sync or renew may grant, in milliseconds."
  @spec max_lease_ms() :: pos_integer()
  def max_lease_ms, do: @max_lease_ms

  @doc "The longest idle period a sync may set, in milliseconds."
  @spec max_idle_ms() :: pos_integer()
  def max_idle_ms, do: @max_idle_ms

  @doc """
  The variables whose values are literal rather than credentials: a
  program's value for one of these is not masked. Every other value is a
  credential from the vault.
  """
  @spec literal_env_names() :: [String.t()]
  def literal_env_names, do: @literal_env_names

  @doc "The variable names no program may define: the keeper's (`Prima.KeeperProtocol`)."
  @spec reserved_env_names() :: [String.t()]
  def reserved_env_names, do: KeeperProtocol.reserved_env_names()

  @doc """
  The terminal type a `terminal` session presents to its process, as
  `TERM`: an xterm with 256 colours. This wire's terminal mode is drawn by
  CYFR's console with xterm.js (`PrismWeb.TerminalComponent`), so a
  terminal client of the wire is an xterm, and this is where that is said
  once.
  """
  @spec terminal_type() :: String.t()
  def terminal_type, do: "xterm-256color"

  @doc """
  The most variables a program's environment may name besides `TERM`: the
  keeper's bound on a spawn's environment (`Prima.KeeperProtocol`) less
  the one a terminal open may add, so its own `TERM` or the default never
  takes a spawn past the bound.
  """
  @spec max_env_names() :: pos_integer()
  def max_env_names, do: KeeperProtocol.request_bounds().max_env - 1

  @doc "The variable name prefixes no program may define: the keeper's (`Prima.KeeperProtocol`)."
  @spec reserved_env_prefixes() :: [String.t()]
  def reserved_env_prefixes, do: KeeperProtocol.reserved_env_prefixes()

  # ————— authentication —————

  @doc "The key control messages are signed with."
  @spec control_key(binary()) :: binary()
  def control_key(key) when byte_size(key) == 32,
    do: MacEnvelope.derive(key, @label <> "/control")

  @doc "The key a sync's environment is sealed with."
  @spec seal_key(binary()) :: binary()
  def seal_key(key) when byte_size(key) == 32, do: MacEnvelope.derive(key, @label <> "/seal")

  @doc "The key one owner, at one generation and epoch, signs its session messages with."
  @spec owner_key(binary(), owner()) :: {:ok, binary()} | {:error, MacEnvelope.invalid_field()}
  def owner_key(key, owner) when byte_size(key) == 32 and is_map(owner),
    do: MacEnvelope.derive(key, @label <> "/owner", @owner_fields, owner)

  @doc "The `x-cyfr-auth` header for a session message of `body`, signed with the owner's key."
  @spec invoke_header(binary(), invoke(), binary()) ::
          {:ok, String.t()} | {:error, MacEnvelope.invalid_field()}
  def invoke_header(owner_key, invoke, body)
      when byte_size(owner_key) == 32 and is_map(invoke) and is_binary(body),
      do: MacEnvelope.header(@envelopes.invoke, owner_key, invoke, body)

  @doc "The `x-cyfr-auth` header for a control message of `body`, signed with the control key."
  @spec control_header(binary(), control(), binary()) ::
          {:ok, String.t()} | {:error, MacEnvelope.invalid_field()}
  def control_header(control_key, control, body)
      when byte_size(control_key) == 32 and is_map(control) and is_binary(body),
      do: MacEnvelope.header(@envelopes.control, control_key, control, body)

  @doc "The canonical string a signature of `kind` covers."
  @spec canonical(kind(), map(), binary()) ::
          {:ok, String.t()} | {:error, MacEnvelope.invalid_field()}
  def canonical(kind, message, body)
      when is_map_key(@envelopes, kind) and is_map(message) and is_binary(body),
      do: MacEnvelope.canonical(Map.fetch!(@envelopes, kind), message, body)

  @doc """
  A request's authenticated fields under the service `key`, or the first
  refusal: `:unknown_version`, `:malformed`, `:outside_window`, `:bad_mac`.
  A control message verifies under the control key, a session message (an
  invoke) under the key of the owner its header names. `now` is in Unix
  milliseconds.
  """
  @spec verify(kind(), binary(), term(), binary(), integer()) ::
          {:ok, map()} | {:error, auth_refusal()}
  def verify(kind, key, header, body, now)
      when is_map_key(@envelopes, kind) and byte_size(key) == 32 and is_binary(body) and
             is_integer(now) do
    envelope = Map.fetch!(@envelopes, kind)

    with {:ok, fields, mac, signing_key} <- parsed(kind, key, header, now),
         :ok <- authentic(MacEnvelope.verify(envelope, signing_key, fields, mac, body)) do
      {:ok, Map.delete(fields, :body_hash)}
    end
  end

  @doc """
  A request's authenticated fields and the body hash its header names,
  verified before the body is read: the same refusals as `verify/5`, in the
  same order, over the header alone. `verify_body/3` then checks the body
  read afterwards, and the pair refuses exactly what `verify/5` refuses.
  """
  @spec verify_header(kind(), binary(), term(), integer()) ::
          {:ok, map(), body_hash()} | {:error, auth_refusal()}
  def verify_header(kind, key, header, now)
      when is_map_key(@envelopes, kind) and byte_size(key) == 32 and is_integer(now) do
    envelope = Map.fetch!(@envelopes, kind)

    with {:ok, fields, mac, signing_key} <- parsed(kind, key, header, now),
         :ok <- authentic(MacEnvelope.verify_header(envelope, signing_key, fields, mac)) do
      {:ok, Map.delete(fields, :body_hash), fields.body_hash}
    end
  end

  @doc "Whether `body` is the one a verified header of `kind` named; another is `{:error, :bad_mac}`."
  @spec verify_body(kind(), body_hash(), binary()) :: :ok | {:error, :bad_mac}
  def verify_body(kind, body_hash, body)
      when is_map_key(@envelopes, kind) and is_binary(body_hash) and is_binary(body) do
    envelope = Map.fetch!(@envelopes, kind)

    if MacEnvelope.verify_body(envelope, %{body_hash: body_hash}, body),
      do: :ok,
      else: {:error, :bad_mac}
  end

  defp parsed(kind, key, header, now) do
    with {:ok, fields, mac} <- MacEnvelope.parse(Map.fetch!(@envelopes, kind), header),
         :ok <- within_window(fields.ts, now),
         {:ok, signing_key} <- signing_key(kind, key, fields) do
      {:ok, fields, mac, signing_key}
    end
  end

  defp signing_key(:control, key, _fields), do: {:ok, control_key(key)}

  # A parsed header's fields are valid field values, so its owner derives.
  defp signing_key(:invoke, key, fields) do
    case owner_key(key, Map.take(fields, Keyword.keys(@owner_fields))) do
      {:ok, owner_key} -> {:ok, owner_key}
      {:error, _invalid} -> {:error, :malformed}
    end
  end

  defp within_window(ts, now) when abs(ts - now) <= @window_ms, do: :ok
  defp within_window(_ts, _now), do: {:error, :outside_window}

  defp authentic(true), do: :ok
  defp authentic(false), do: {:error, :bad_mac}

  @doc """
  Seal a sync's environment JSON for one owner in one service lifetime.
  `iv` is 12 random bytes unless given.
  """
  @spec seal(binary(), owner(), String.t(), binary(), binary()) ::
          {:ok, String.t()} | {:error, MacEnvelope.invalid_field()}
  def seal(seal_key, owner, boot, plaintext, iv \\ :crypto.strong_rand_bytes(12))
      when byte_size(seal_key) == 32 and is_map(owner) and is_binary(plaintext) and
             byte_size(iv) == 12 do
    MacEnvelope.seal(
      seal_key,
      @label <> "/seal",
      @seal_fields,
      Map.put(owner, :boot, boot),
      plaintext,
      iv
    )
  end

  @doc "Open what `seal/5` sealed for the same owner and service lifetime."
  @spec open(binary(), owner(), String.t(), term()) ::
          {:ok, binary()} | {:error, :unsealable | MacEnvelope.invalid_field()}
  def open(seal_key, owner, boot, sealed) when byte_size(seal_key) == 32 and is_map(owner),
    do:
      MacEnvelope.open(
        seal_key,
        @label <> "/seal",
        @seal_fields,
        Map.put(owner, :boot, boot),
        sealed
      )

  # ————— the health probe —————

  @doc "The health probe's body: `{\"version\": #{@version}}`."
  @spec health_body() :: binary()
  def health_body, do: Jason.encode!(%{"version" => @version})

  @doc """
  A health probe's body, read strictly: exactly `{"version": #{@version}}`. Another
  version, or none, is `{:error, {:version, presented}}`; anything else
  `:not_json` or `{:unknown_field, name}`.
  """
  @spec read_health(binary()) :: :ok | {:error, read_error()}
  def read_health(body) when is_binary(body) do
    with {:ok, wire} <- object(body),
         :ok <- current_version(wire),
         :ok <- exact(wire, ~w(version), "") do
      :ok
    end
  end

  # ————— control messages —————

  @doc "The body of a control message, checked as `read_control/1` will check it."
  @spec encode_control(control_message()) :: {:ok, binary()} | {:error, read_error()}
  def encode_control(%{type: type} = message) when type in @control_types do
    wire = message |> packs_flag() |> wire() |> Map.put("version", @version)

    with {:ok, _message} <- read_control_wire(wire),
         body = Jason.encode!(wire),
         :ok <- admit(byte_size(body), :control, @max_control_bytes) do
      {:ok, body}
    end
  end

  @doc "A control message's body, read strictly: its size, its version, its type, then every member."
  @spec read_control(binary()) :: {:ok, control_message()} | {:error, read_error()}
  def read_control(body) when is_binary(body) do
    with :ok <- admit(byte_size(body), :control, @max_control_bytes),
         {:ok, wire} <- object(body) do
      read_control_wire(wire)
    end
  end

  defp read_control_wire(wire) do
    with :ok <- current_version(wire),
         {:ok, type} <- typed(wire, @control_types),
         :ok <-
           exact(
             wire,
             Map.fetch!(@control_fields, type),
             Map.get(@control_optional, type, []),
             ""
           ) do
      read_control_typed(type, wire)
    end
  end

  defp typed(wire, types) do
    case Map.fetch(wire, "type") do
      {:ok, value} ->
        case Enum.find(types, &(is_binary(value) and Atom.to_string(&1) == value)) do
          nil -> {:error, {:unknown_type, value}}
          type -> {:ok, type}
        end

      :error ->
        {:error, {:missing_field, "type"}}
    end
  end

  defp read_control_typed(:hello, wire) do
    with {:ok, g} <- positive(wire, "g", ""),
         {:ok, cyfr_boot} <- field_text(wire, "cyfr_boot", "") do
      {:ok, %{type: :hello, g: g, cyfr_boot: cyfr_boot}}
    end
  end

  defp read_control_typed(:reconcile, wire) do
    with {:ok, keep} <- owners(wire, "keep", [:e], nil),
         do: {:ok, %{type: :reconcile, keep: keep}}
  end

  defp read_control_typed(:sync, wire) do
    with {:ok, owner} <- owner(wire["owner"], "owner", []),
         {:ok, ceiling} <-
           optional(wire, "athanor_memory_bytes", &positive_value(&1, "athanor_memory_bytes")),
         {:ok, e} <- positive(wire, "e", ""),
         {:ok, lease_ms} <- period(wire, "lease_ms", @max_lease_ms),
         {:ok, idle_ms} <- period(wire, "idle_ms", @max_idle_ms),
         {:ok, programs} <- programs(wire["programs"]),
         {:ok, sealed} <- sealed(wire["sealed"]) do
      {:ok,
       %{
         type: :sync,
         owner: owner,
         athanor_memory_bytes: ceiling,
         e: e,
         lease_ms: lease_ms,
         idle_ms: idle_ms,
         programs: programs,
         sealed: sealed
       }}
    end
  end

  defp read_control_typed(:renew, wire) do
    with {:ok, lease_ms} <- period(wire, "lease_ms", @max_lease_ms),
         {:ok, owners} <- owners(wire, "owners", [:e], nil) do
      {:ok, %{type: :renew, lease_ms: lease_ms, owners: owners}}
    end
  end

  defp read_control_typed(:release, wire) do
    with {:ok, owners} <- owners(wire, "owners", [:e], nil),
         do: {:ok, %{type: :release, owners: owners}}
  end

  defp read_control_typed(:status, wire) do
    with {:ok, owners} <- owners(wire, "owners", [], @max_status_owners),
         do: {:ok, %{type: :status, owners: owners}}
  end

  defp read_control_typed(:homes, _wire), do: {:ok, %{type: :homes}}

  defp read_control_typed(:home, wire) do
    with {:ok, op} <- roster(wire, "op", @home_ops, ""),
         {:ok, athanor} <- field_text(wire, "athanor", ""),
         {:ok, home_id} <- home_id_member(wire, "home_id", "") do
      {:ok, %{type: :home, op: op, athanor: athanor, home_id: home_id}}
    end
  end

  defp read_control_typed(:remove_disk, wire) do
    with {:ok, athanor} <- field_text(wire, "athanor", ""),
         do: {:ok, %{type: :remove_disk, athanor: athanor}}
  end

  defp home_id_member(wire, name, at) do
    value = wire[name]
    if home_id?(value), do: {:ok, value}, else: {:error, {:invalid_field, at <> name}}
  end

  defp period(wire, name, max) do
    case wire[name] do
      value when is_integer(value) and value > max -> {:error, {:out_of_range, name, value, max}}
      value when is_integer(value) and value >= 1 -> {:ok, value}
      _ -> {:error, {:invalid_field, name}}
    end
  end

  defp sealed(value) when is_binary(value) and value != "" do
    case Base.url_decode64(value, padding: false) do
      {:ok, _bytes} -> {:ok, value}
      :error -> {:error, {:invalid_field, "sealed"}}
    end
  end

  defp sealed(_value), do: {:error, {:invalid_field, "sealed"}}

  # A sync's programs: the count first, then each definition in order.
  defp programs(list) when is_list(list) and list != [] do
    if length(list) > @max_programs do
      {:error, {:too_many, :programs, length(list), @max_programs}}
    else
      list
      |> Enum.with_index()
      |> reduce_ok(MapSet.new(), fn {program, index}, seen ->
        at = "programs[#{index}]"

        with {:ok, program} <- program(program, at),
             false <- MapSet.member?(seen, program.name) && {:error, {:duplicate, at <> ".name"}} do
          {:ok, program, MapSet.put(seen, program.name)}
        end
      end)
    end
  end

  defp programs(_list), do: {:error, {:invalid_field, "programs"}}

  defp program(%{} = wire, at) do
    with :ok <- exact(wire, @program_fields, @program_optional, at <> "."),
         {:ok, name} <- program_name(wire["name"], at <> ".name"),
         {:ok, command} <- command(wire["command"], at <> ".command"),
         {:ok, env_names} <- env_names(wire["env_names"], at <> ".env_names"),
         {:ok, home} <- roster(wire, "home", @homes, at <> "."),
         {:ok, home_max_bytes} <-
           optional(wire, "home_max_bytes", &home_max_bytes(&1, home, at <> ".home_max_bytes")),
         {:ok, hosts} <- optional(wire, "hosts", &hosts(&1, at <> ".hosts")),
         {:ok, packs} <- optional(wire, "packs", &loads_packs(&1, at <> ".packs")) do
      {:ok,
       %{
         name: name,
         command: command,
         env_names: env_names,
         home: home,
         home_max_bytes: home_max_bytes,
         hosts: hosts,
         packs: packs == true
       }}
    end
  end

  defp program(_wire, at), do: {:error, {:invalid_field, at}}

  # A disk bound is a kept home's alone.
  defp home_max_bytes(value, :kept, at) do
    if is_integer(value) and value >= 1 and
         value <= KeeperProtocol.request_bounds().max_home_bytes,
       do: {:ok, value},
       else: {:error, {:invalid_field, at}}
  end

  defp home_max_bytes(_value, _home, at), do: {:error, {:invalid_field, at}}

  # The keeper's rule for a spawn's hosts, which the program's processes
  # carry to it.
  defp hosts(hosts, at) do
    if KeeperProtocol.valid_hosts?(hosts), do: {:ok, hosts}, else: {:error, {:invalid_field, at}}
  end

  # A program that loads packs says so, and one that loads none carries no
  # member: present, it is true.
  defp loads_packs(true, _at), do: {:ok, true}
  defp loads_packs(_value, at), do: {:error, {:invalid_field, at}}

  defp program_name(name, at) do
    if is_binary(name) and Regex.match?(@program_name, name),
      do: {:ok, name},
      else: {:error, {:invalid_field, at}}
  end

  defp command(command, at) when is_binary(command) do
    case check_command(command) do
      :ok ->
        {:ok, command}

      {:error, :too_long} ->
        {:error, {:too_large, :command, byte_size(command), @max_command_bytes}}

      {:error, :vault_reference} ->
        {:error, {:vault_reference, at}}

      {:error, _invalid} ->
        {:error, {:invalid_field, at}}
    end
  end

  defp command(_command, at), do: {:error, {:invalid_field, at}}

  defp env_names(names, at) when is_list(names) do
    names
    |> Enum.with_index()
    |> reduce_ok(MapSet.new(), fn {name, index}, seen ->
      path = "#{at}[#{index}]"

      cond do
        not is_binary(name) or not Regex.match?(@env_name, name) ->
          {:error, {:invalid_field, path}}

        MapSet.member?(seen, name) ->
          {:error, {:duplicate, path}}

        name in reserved_env_names() or String.starts_with?(name, reserved_env_prefixes()) ->
          {:error, {:reserved_env_name, name}}

        true ->
          {:ok, name, MapSet.put(seen, name)}
      end
    end)
  end

  defp env_names(_names, at), do: {:error, {:invalid_field, at}}

  # ————— control answers —————

  @doc "The body of the answer to a control message of `type`, checked as `read_answer/2` will check it."
  @spec encode_answer(control_type(), answer()) :: {:ok, binary()} | {:error, read_error()}
  def encode_answer(type, answer) when type in @control_types and is_map(answer) do
    wire = answer |> wire() |> Map.put("version", @version)

    with :ok <- exact(wire, Map.fetch!(@answer_fields, type), ""),
         {:ok, _answer} <- read_answer_typed(type, wire),
         body = Jason.encode!(wire),
         :ok <- admit_answer(type, byte_size(body)) do
      {:ok, body}
    end
  end

  @doc "The answer to a control message of `type`, read strictly: its size, its version, then every member."
  @spec read_answer(control_type(), binary()) :: {:ok, answer()} | {:error, read_error()}
  def read_answer(type, body) when type in @control_types and is_binary(body) do
    with :ok <- admit_answer(type, byte_size(body)),
         {:ok, wire} <- object(body),
         :ok <- current_version(wire),
         :ok <- exact(wire, Map.fetch!(@answer_fields, type), "") do
      read_answer_typed(type, wire)
    end
  end

  defp admit_answer(:status, bytes), do: admit(bytes, :status_answer, @max_status_answer_bytes)
  defp admit_answer(_type, bytes), do: admit(bytes, :answer, @max_control_bytes)

  defp read_answer_typed(:hello, wire) do
    with {:ok, boot} <- field_text(wire, "boot", ""),
         {:ok, pool} <- pool(wire["pool"]) do
      {:ok, %{boot: boot, pool: pool}}
    end
  end

  defp read_answer_typed(type, wire) when type in [:reconcile, :release] do
    with {:ok, released} <- owners(wire, "released", [:g, :e], nil),
         do: {:ok, %{released: released}}
  end

  defp read_answer_typed(:sync, wire) do
    with {:ok, status} <- roster(wire, "status", @owner_states, ""),
         {:ok, programs} <- list(wire, "programs", :programs, @max_programs, &program_summary/2) do
      {:ok, %{status: status, programs: programs}}
    end
  end

  defp read_answer_typed(:renew, wire) do
    with {:ok, renewed} <- owners(wire, "renewed", [:e, :state], nil),
         {:ok, unknown} <- owners(wire, "unknown", [:e], nil) do
      {:ok, %{renewed: renewed, unknown: unknown}}
    end
  end

  defp read_answer_typed(:status, wire) do
    with {:ok, owners} <-
           owners(
             wire,
             "owners",
             [:g, :e, :state, :lease_ms_left, :programs],
             @max_status_owners
           ),
         do: {:ok, %{owners: owners}}
  end

  defp read_answer_typed(:homes, wire) do
    case wire["homes"] do
      list when is_list(list) ->
        list
        |> Enum.with_index()
        |> reduce_ok(nil, fn {id, index}, nil ->
          if home_id?(id), do: {:ok, id, nil}, else: {:error, {:invalid_field, "homes[#{index}]"}}
        end)
        |> case do
          {:ok, homes} -> {:ok, %{homes: homes}}
          error -> error
        end

      _ ->
        {:error, {:invalid_field, "homes"}}
    end
  end

  defp read_answer_typed(:home, wire) do
    with {:ok, home_id} <- home_id_member(wire, "home_id", ""),
         {:ok, state} <- roster(wire, "state", @home_states, "") do
      {:ok, %{home_id: home_id, state: state}}
    end
  end

  defp read_answer_typed(:remove_disk, wire) do
    with {:ok, athanor} <- field_text(wire, "athanor", ""),
         {:ok, state} <- roster(wire, "state", @disk_states, "") do
      {:ok, %{athanor: athanor, state: state}}
    end
  end

  defp pool(%{} = wire) do
    with :ok <- exact(wire, ~w(size free), "pool."),
         {:ok, size} <- count(wire, "size", "pool."),
         {:ok, free} <- count(wire, "free", "pool.") do
      {:ok, %{size: size, free: free}}
    end
  end

  defp pool(_wire), do: {:error, {:invalid_field, "pool"}}

  defp program_summary(%{} = wire, at) do
    with :ok <- exact(wire, ~w(name status), at <> "."),
         {:ok, name} <- program_name(wire["name"], at <> ".name"),
         {:ok, status} <- roster(wire, "status", @program_statuses, at <> ".") do
      {:ok, %{name: name, status: status}}
    end
  end

  defp program_summary(_wire, at), do: {:error, {:invalid_field, at}}

  defp program_report(%{} = wire, at) do
    p = at <> "."

    with :ok <- exact(wire, @program_report_fields, @program_report_optional, p),
         {:ok, name} <- program_name(wire["name"], p <> "name"),
         {:ok, status} <- roster(wire, "status", @program_statuses, p),
         {:ok, restarts} <- count(wire, "restarts", p),
         {:ok, error} <- optional(wire, "error", &text_value(&1, p <> "error")),
         {:ok, home} <- roster(wire, "home", @homes, p),
         {:ok, stderr_tail, stderr_bytes} <- stderr(wire, home, p),
         {:ok, home_bytes} <- optional(wire, "home_bytes", &count_value(&1, p <> "home_bytes")),
         {:ok, over_cap} <- boolean(wire, "over_cap", p),
         {:ok, sessions} <- count(wire, "sessions", p) do
      {:ok,
       %{
         name: name,
         status: status,
         restarts: restarts,
         error: error,
         stderr_tail: stderr_tail,
         stderr_bytes: stderr_bytes,
         home: home,
         home_bytes: home_bytes,
         over_cap: over_cap,
         sessions: sessions
       }}
    end
  end

  defp program_report(_wire, at), do: {:error, {:invalid_field, at}}

  # A scratch program reports its stderr's masked tail; a kept one only how
  # many bytes of it there are, never their text.
  defp stderr(wire, :scratch, p) do
    with false <-
           is_map_key(wire, "stderr_bytes") && {:error, {:unknown_field, p <> "stderr_bytes"}},
         {:ok, tail} <- text(wire, "stderr_tail", p),
         do: {:ok, tail, nil}
  end

  defp stderr(wire, :kept, p) do
    with false <-
           is_map_key(wire, "stderr_tail") && {:error, {:unknown_field, p <> "stderr_tail"}},
         {:ok, bytes} <- count(wire, "stderr_bytes", p),
         do: {:ok, nil, bytes}
  end

  # ————— owners —————

  # A list of owners, each `athanor` and `server` and the members `extra`
  # names; a list past `max` is refused before any entry is read.
  defp owners(wire, name, extra, max) do
    case wire[name] do
      list when is_list(list) and is_integer(max) and length(list) > max ->
        {:error, {:too_many, :owners, length(list), max}}

      list when is_list(list) ->
        list
        |> Enum.with_index()
        |> reduce_ok(nil, fn {entry, index}, nil ->
          with {:ok, owner} <- owner(entry, "#{name}[#{index}]", extra),
               do: {:ok, owner, nil}
        end)

      _ ->
        {:error, {:invalid_field, name}}
    end
  end

  defp owner(%{} = wire, at, extra) do
    names = ["athanor", "server" | Enum.map(extra, &Atom.to_string/1)]

    with :ok <- exact(wire, names, at <> "."),
         {:ok, athanor} <- field_text(wire, "athanor", at <> "."),
         {:ok, server} <- field_text(wire, "server", at <> ".") do
      Enum.reduce_while(extra, {:ok, %{athanor: athanor, server: server}}, fn member,
                                                                              {:ok, owner} ->
        case owner_member(member, wire, at <> ".") do
          {:ok, value} -> {:cont, {:ok, Map.put(owner, member, value)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp owner(_wire, at, _extra), do: {:error, {:invalid_field, at}}

  defp owner_member(member, wire, at) when member in [:g, :e],
    do: positive(wire, Atom.to_string(member), at)

  defp owner_member(:lease_ms_left, wire, at), do: count(wire, "lease_ms_left", at)
  defp owner_member(:state, wire, at), do: roster(wire, "state", @owner_states, at)

  defp owner_member(:programs, wire, at) do
    case wire["programs"] do
      list when is_list(list) and length(list) <= @max_programs ->
        list
        |> Enum.with_index()
        |> reduce_ok(nil, fn {entry, index}, nil ->
          with {:ok, report} <- program_report(entry, "#{at}programs[#{index}]"),
               do: {:ok, report, nil}
        end)

      list when is_list(list) ->
        {:error, {:too_many, :programs, length(list), @max_programs}}

      _ ->
        {:error, {:invalid_field, at <> "programs"}}
    end
  end

  # ————— session messages —————

  @doc "The body of a session message, checked as `read_session/1` will check it."
  @spec encode_session(session_message()) :: {:ok, binary()} | {:error, read_error()}
  def encode_session(%{type: type} = message) when type in @session_types do
    wire = message |> base64(:bytes) |> base64(:part) |> wire() |> Map.put("version", @version)

    with {:ok, _message} <- read_session_wire(wire),
         body = Jason.encode!(wire),
         :ok <- admit(byte_size(body), :session, @max_session_bytes) do
      {:ok, body}
    end
  end

  @doc "A session message's body, read strictly: its size, its version, its type, then every member."
  @spec read_session(binary()) :: {:ok, session_message()} | {:error, read_error()}
  def read_session(body) when is_binary(body) do
    with :ok <- admit(byte_size(body), :session, @max_session_bytes),
         {:ok, wire} <- object(body) do
      read_session_wire(wire)
    end
  end

  defp read_session_wire(wire) do
    with :ok <- current_version(wire),
         {:ok, type} <- typed(wire, @session_types),
         :ok <-
           exact(
             wire,
             Map.fetch!(@session_fields, type),
             Map.get(@session_optional, type, []),
             ""
           ),
         {:ok, owner} <- owner(wire["owner"], "owner", []),
         {:ok, e} <- positive(wire, "e", "") do
      read_session_typed(type, wire, %{type: type, owner: owner, e: e})
    end
  end

  defp read_session_typed(:open, wire, message) do
    with {:ok, named} <- named_lifetime(wire),
         {:ok, argv} <- argv(wire["argv"]),
         {:ok, rows, cols} <- open_size(wire, named.mode),
         {:ok, packs} <- optional(wire, "packs", &digest/1) do
      {:ok,
       message
       |> Map.merge(named)
       |> Map.merge(%{argv: argv, rows: rows, cols: cols, packs: packs})}
    end
  end

  defp read_session_typed(:packs_hold, wire, message) do
    with {:ok, named} <- named_lifetime(wire),
         {:ok, digest} <- digest(wire["digest"]),
         do: {:ok, message |> Map.merge(named) |> Map.put(:digest, digest)}
  end

  defp read_session_typed(:packs_put, wire, message) do
    with {:ok, named} <- named_lifetime(wire),
         {:ok, digest} <- digest(wire["digest"]),
         {:ok, seq} <- count(wire, "seq", ""),
         true <- seq <= @max_pack_seq || {:error, {:out_of_range, "seq", seq, @max_pack_seq}},
         {:ok, last} <- boolean(wire, "last", ""),
         {:ok, part} <- part(wire["part"]) do
      {:ok,
       message
       |> Map.merge(named)
       |> Map.merge(%{digest: digest, seq: seq, last: last, part: part})}
    end
  end

  defp read_session_typed(:send, wire, message) do
    with {:ok, session} <- session_id(wire["session"]),
         {:ok, lines} <- lines(wire["lines"]) do
      {:ok, Map.merge(message, %{session: session, lines: lines})}
    end
  end

  defp read_session_typed(:recv, wire, message) do
    with {:ok, session} <- session_id(wire["session"]),
         {:ok, after_seq} <- count(wire, "after", ""),
         {:ok, max_wait_ms} <- wait(wire["max_wait_ms"]) do
      {:ok, Map.merge(message, %{session: session, after: after_seq, max_wait_ms: max_wait_ms})}
    end
  end

  defp read_session_typed(:input, wire, message) do
    with {:ok, session} <- session_id(wire["session"]),
         {:ok, bytes} <- input_bytes(wire["bytes"]) do
      {:ok, Map.merge(message, %{session: session, bytes: bytes})}
    end
  end

  defp read_session_typed(:output, wire, message) do
    with {:ok, session} <- session_id(wire["session"]),
         {:ok, after_seq} <- count(wire, "after", ""),
         {:ok, max_wait_ms} <- wait(wire["max_wait_ms"]) do
      {:ok, Map.merge(message, %{session: session, after: after_seq, max_wait_ms: max_wait_ms})}
    end
  end

  defp read_session_typed(:resize, wire, message) do
    with {:ok, session} <- session_id(wire["session"]),
         {:ok, rows} <- size(wire, "rows"),
         {:ok, cols} <- size(wire, "cols") do
      {:ok, Map.merge(message, %{session: session, rows: rows, cols: cols})}
    end
  end

  # What an open and a close name alike: one lifetime of one key.
  defp named_lifetime(wire) do
    with {:ok, program} <- program_name(wire["program"], "program"),
         {:ok, home_id} <- optional(wire, "home_id", &home_id_value/1),
         {:ok, key} <- key(wire["key"]),
         {:ok, mode} <- roster(wire, "mode", @modes, ""),
         {:ok, lifetime} <- lifetime(wire["lifetime"]) do
      {:ok, %{program: program, home_id: home_id, key: key, mode: mode, lifetime: lifetime}}
    end
  end

  defp lifetime(text) do
    if lifetime?(text), do: {:ok, text}, else: {:error, {:invalid_field, "lifetime"}}
  end

  defp key(key) do
    if is_binary(key) and byte_size(key) <= @max_key_bytes and Regex.match?(@key_text, key),
      do: {:ok, key},
      else: {:error, {:invalid_field, "key"}}
  end

  defp session_id(id) do
    if is_binary(id) and Regex.match?(@session_id, id),
      do: {:ok, id},
      else: {:error, {:invalid_field, "session"}}
  end

  # A terminal's size, named by a terminal open and by no run open.
  defp open_size(wire, :run) do
    case Enum.find(~w(rows cols), &is_map_key(wire, &1)) do
      nil -> {:ok, nil, nil}
      name -> {:error, {:unknown_field, name}}
    end
  end

  defp open_size(wire, :terminal) do
    with :ok <- exact(Map.take(wire, ~w(rows cols)), ~w(rows cols), ""),
         {:ok, rows} <- size(wire, "rows"),
         {:ok, cols} <- size(wire, "cols"),
         do: {:ok, rows, cols}
  end

  defp size(wire, name) do
    value = wire[name]

    if is_integer(value) and value >= 1 and value <= max_pty_size(),
      do: {:ok, value},
      else: {:error, {:invalid_field, name}}
  end

  # A set digest: `sha256:` and 64 lowercase hex digits.
  defp digest(text) do
    if is_binary(text) and Regex.match?(@digest, text),
      do: {:ok, text},
      else: {:error, {:invalid_field, "digest"}}
  end

  # A put's part: standard base64 of at most `max_pack_part_bytes` bytes,
  # none for a last part that carries nothing more.
  defp part(text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, bytes} when byte_size(bytes) > @max_pack_part_bytes ->
        {:error, {:too_large, :part, byte_size(bytes), @max_pack_part_bytes}}

      {:ok, bytes} ->
        {:ok, bytes}

      :error ->
        {:error, {:invalid_field, "part"}}
    end
  end

  defp part(_text), do: {:error, {:invalid_field, "part"}}

  # A terminal's input: standard base64 of 1 to `max_chunk_bytes` bytes.
  defp input_bytes(text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, ""} ->
        {:error, {:invalid_field, "bytes"}}

      {:ok, bytes} when byte_size(bytes) > @max_chunk_bytes ->
        {:error, {:too_large, :chunk, byte_size(bytes), @max_chunk_bytes}}

      {:ok, bytes} ->
        {:ok, bytes}

      :error ->
        {:error, {:invalid_field, "bytes"}}
    end
  end

  defp input_bytes(_text), do: {:error, {:invalid_field, "bytes"}}

  defp argv(argv) when is_list(argv) do
    if length(argv) > @max_argv do
      {:error, {:too_many, :argv, length(argv), @max_argv}}
    else
      argv
      |> Enum.with_index()
      |> reduce_ok(nil, fn {arg, index}, nil ->
        if is_binary(arg) and byte_size(arg) <= @max_command_bytes and
             not String.contains?(arg, <<0>>),
           do: {:ok, arg, nil},
           else: {:error, {:invalid_field, "argv[#{index}]"}}
      end)
    end
  end

  defp argv(_argv), do: {:error, {:invalid_field, "argv"}}

  defp lines(lines) when is_list(lines) do
    lines
    |> Enum.with_index()
    |> reduce_ok(nil, fn {line, index}, nil ->
      cond do
        not is_binary(line) or String.contains?(line, ["\n", <<0>>]) ->
          {:error, {:invalid_field, "lines[#{index}]"}}

        byte_size(line) > @max_line_bytes ->
          {:error, {:too_large, :line, byte_size(line), @max_line_bytes}}

        true ->
          {:ok, line, nil}
      end
    end)
  end

  defp lines(_lines), do: {:error, {:invalid_field, "lines"}}

  defp wait(value) when is_integer(value) and value > @max_recv_wait_ms,
    do: {:error, {:out_of_range, "max_wait_ms", value, @max_recv_wait_ms}}

  defp wait(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp wait(_value), do: {:error, {:invalid_field, "max_wait_ms"}}

  # ————— session answers —————

  @doc "The body of the answer to a session message of `type`, checked as `read_session_answer/2` will check it."
  @spec encode_session_answer(session_type(), session_answer()) ::
          {:ok, binary()} | {:error, read_error()}
  def encode_session_answer(type, answer) when type in @session_types and is_map(answer) do
    answer =
      if is_list(answer[:chunks]),
        do: %{answer | chunks: Enum.map(answer.chunks, &base64(&1, :bytes))},
        else: answer

    wire = answer |> wire() |> Map.put("version", @version)

    with :ok <-
           exact(
             wire,
             Map.fetch!(@session_answer_fields, type),
             Map.get(@session_answer_optional, type, []),
             ""
           ),
         {:ok, _answer} <- read_session_answer_typed(type, wire),
         body = Jason.encode!(wire),
         :ok <- admit(byte_size(body), :session, @max_session_bytes) do
      {:ok, body}
    end
  end

  @doc "The answer to a session message of `type`, read strictly: its size, its version, then every member."
  @spec read_session_answer(session_type(), binary()) ::
          {:ok, session_answer()} | {:error, read_error()}
  def read_session_answer(type, body) when type in @session_types and is_binary(body) do
    with :ok <- admit(byte_size(body), :session, @max_session_bytes),
         {:ok, wire} <- object(body),
         :ok <- current_version(wire),
         :ok <-
           exact(
             wire,
             Map.fetch!(@session_answer_fields, type),
             Map.get(@session_answer_optional, type, []),
             ""
           ) do
      read_session_answer_typed(type, wire)
    end
  end

  defp read_session_answer_typed(:open, wire) do
    with {:ok, status} <- roster(wire, "status", [:running], ""),
         {:ok, session} <- session_id(wire["session"]),
         {:ok, resumed} <- boolean(wire, "resumed", "") do
      {:ok, %{status: status, session: session, resumed: resumed}}
    end
  end

  defp read_session_answer_typed(:packs_hold, wire) do
    with {:ok, state} <- roster(wire, "state", [:held, :missing], ""),
         do: packs_state(state, wire)
  end

  defp read_session_answer_typed(:packs_put, wire) do
    with {:ok, state} <- roster(wire, "state", [:taken, :held], ""), do: packs_state(state, wire)
  end

  defp read_session_answer_typed(type, wire) when type in [:send, :input, :resize] do
    with {:ok, status} <- roster(wire, "status", [:running, :ended], ""),
         {:ok, ended_by} <- optional(wire, "ended_by", &ended_by(&1, status == :running)),
         do: {:ok, %{status: status, ended_by: ended_by}}
  end

  defp read_session_answer_typed(:recv, wire) do
    with {:ok, lines} <- seq_lines(wire["lines"]),
         {:ok, dropped} <- count(wire, "dropped", ""),
         {:ok, running} <- boolean(wire, "running", ""),
         {:ok, exit_code} <- optional(wire, "exit_code", &exit_code(&1, running)),
         {:ok, ended_by} <- optional(wire, "ended_by", &ended_by(&1, running)) do
      {:ok,
       %{
         lines: lines,
         dropped: dropped,
         running: running,
         exit_code: exit_code,
         ended_by: ended_by
       }}
    end
  end

  defp read_session_answer_typed(:output, wire) do
    with {:ok, chunks} <- seq_chunks(wire["chunks"]),
         {:ok, dropped} <- count(wire, "dropped", ""),
         {:ok, running} <- boolean(wire, "running", ""),
         {:ok, exit_code} <- optional(wire, "exit_code", &exit_code(&1, running)),
         {:ok, ended_by} <- optional(wire, "ended_by", &ended_by(&1, running)) do
      {:ok,
       %{
         chunks: chunks,
         dropped: dropped,
         running: running,
         exit_code: exit_code,
         ended_by: ended_by
       }}
    end
  end

  # `held` names the generation held, and no other state names one.
  defp packs_state(:held, wire) do
    with :ok <- exact(Map.take(wire, ~w(digest)), ~w(digest), ""),
         {:ok, digest} <- digest(wire["digest"]),
         do: {:ok, %{state: :held, digest: digest}}
  end

  defp packs_state(state, wire) do
    if is_map_key(wire, "digest"),
      do: {:error, {:unknown_field, "digest"}},
      else: {:ok, %{state: state}}
  end

  # An exit status, only of a session that is no longer running.
  defp exit_code(code, false) when is_integer(code) and code in 0..255, do: {:ok, code}
  defp exit_code(_code, _running), do: {:error, {:invalid_field, "exit_code"}}

  # What ended a session for memory, only of a session that ended.
  defp ended_by("cap", false), do: {:ok, :cap}
  defp ended_by("machine", false), do: {:ok, :machine}
  defp ended_by("either", false), do: {:ok, :either}

  defp ended_by(_cause, _running), do: {:error, {:invalid_field, "ended_by"}}

  # Lines in rising sequence, each at most a line's bound.
  defp seq_lines(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> reduce_ok(0, fn {entry, index}, last ->
      at = "lines[#{index}]"

      with %{} <- entry,
           :ok <- exact(entry, ~w(seq text), at <> "."),
           {:ok, seq} <- positive(entry, "seq", at <> "."),
           true <- seq > last || {:error, {:invalid_field, at <> ".seq"}},
           {:ok, text} <- text(entry, "text", at <> "."),
           true <- byte_size(text) <= @max_line_bytes || {:error, {:invalid_field, at <> ".text"}} do
        {:ok, %{seq: seq, text: text}, seq}
      else
        {:error, _} = error -> error
        _ -> {:error, {:invalid_field, at}}
      end
    end)
  end

  defp seq_lines(_list), do: {:error, {:invalid_field, "lines"}}

  # Chunks in rising sequence, each standard base64 of 1 to a chunk's bound.
  defp seq_chunks(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> reduce_ok(0, fn {entry, index}, last ->
      at = "chunks[#{index}]"

      with %{} <- entry,
           :ok <- exact(entry, ~w(seq bytes), at <> "."),
           {:ok, seq} <- positive(entry, "seq", at <> "."),
           true <- seq > last || {:error, {:invalid_field, at <> ".seq"}},
           {:ok, bytes} <- chunk_bytes(entry["bytes"], at <> ".bytes") do
        {:ok, %{seq: seq, bytes: bytes}, seq}
      else
        {:error, _} = error -> error
        _ -> {:error, {:invalid_field, at}}
      end
    end)
  end

  defp seq_chunks(_list), do: {:error, {:invalid_field, "chunks"}}

  defp chunk_bytes(text, at) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, bytes} when bytes != "" and byte_size(bytes) <= @max_chunk_bytes -> {:ok, bytes}
      _ -> {:error, {:invalid_field, at}}
    end
  end

  defp chunk_bytes(_text, at), do: {:error, {:invalid_field, at}}

  # ————— closes —————

  @doc "The body of a close, checked as `read_close/1` will check it."
  @spec encode_close(close_message()) :: {:ok, binary()} | {:error, read_error()}
  def encode_close(%{} = message) do
    wire = message |> wire() |> Map.put("version", @version)

    with {:ok, _message} <- read_close_wire(wire),
         body = Jason.encode!(wire),
         :ok <- admit(byte_size(body), :control, @max_control_bytes) do
      {:ok, body}
    end
  end

  @doc "A close's body, read strictly: its size, its version, then every member."
  @spec read_close(binary()) :: {:ok, close_message()} | {:error, read_error()}
  def read_close(body) when is_binary(body) do
    with :ok <- admit(byte_size(body), :control, @max_control_bytes),
         {:ok, wire} <- object(body) do
      read_close_wire(wire)
    end
  end

  defp read_close_wire(wire) do
    with :ok <- current_version(wire),
         :ok <- exact(wire, @close_fields, @close_optional, ""),
         {:ok, owner} <- owner(wire["owner"], "owner", []),
         {:ok, e} <- positive(wire, "e", ""),
         {:ok, named} <- named_lifetime(wire) do
      {:ok, Map.merge(named, %{owner: owner, e: e})}
    end
  end

  @doc "The body of a close's answer, checked as `read_close_answer/1` will check it."
  @spec encode_close_answer(%{status: :closed}) :: {:ok, binary()} | {:error, read_error()}
  def encode_close_answer(%{} = answer) do
    wire = answer |> wire() |> Map.put("version", @version)

    with {:ok, _answer} <- read_close_answer_wire(wire), do: {:ok, Jason.encode!(wire)}
  end

  @doc "A close's answer, read strictly: its size, its version, then every member."
  @spec read_close_answer(binary()) :: {:ok, %{status: :closed}} | {:error, read_error()}
  def read_close_answer(body) when is_binary(body) do
    with :ok <- admit(byte_size(body), :answer, @max_control_bytes),
         {:ok, wire} <- object(body) do
      read_close_answer_wire(wire)
    end
  end

  defp read_close_answer_wire(wire) do
    with :ok <- current_version(wire),
         :ok <- exact(wire, @close_answer_fields, ""),
         {:ok, status} <- roster(wire, "status", [:closed], ""),
         do: {:ok, %{status: status}}
  end

  # ————— refusals —————

  @doc """
  The body a refusal is answered with: `{"version": #{@version}, "error": <code>}`,
  and for a session the pool found no room for, `held` beside them.
  """
  @spec encode_refusal(refusal()) :: binary()
  def encode_refusal({:capacity, held}) do
    Jason.encode!(%{
      "version" => @version,
      "error" => "capacity",
      "held" => Prima.LocusPool.encode_held(held)
    })
  end

  def encode_refusal(refusal),
    do: Jason.encode!(%{"version" => @version, "error" => Atom.to_string(code(refusal))})

  @doc """
  A refusal's body, read strictly: its code, or `{:capacity, held}` for a
  `capacity` that carries `held`, which no other code carries.
  """
  @spec read_refusal(binary()) ::
          {:ok, code() | {:capacity, Prima.LocusPool.held()}} | {:error, read_error()}
  def read_refusal(body) when is_binary(body) do
    with :ok <- admit(byte_size(body), :answer, @max_control_bytes),
         {:ok, wire} <- object(body),
         :ok <- current_version(wire),
         :ok <- exact(wire, ~w(version error), ~w(held), ""),
         {:ok, code} <- roster(wire, "error", @classes, "") do
      refusal_held(code, wire)
    end
  end

  defp refusal_held(code, wire) when not is_map_key(wire, "held"), do: {:ok, code}

  defp refusal_held(:capacity, %{"held" => held}) do
    case Prima.LocusPool.read_held(held) do
      {:ok, held} -> {:ok, {:capacity, held}}
      :error -> {:error, {:invalid_field, "held"}}
    end
  end

  defp refusal_held(_code, _wire), do: {:error, {:unknown_field, "held"}}

  @doc """
  The refusal a body that does not read is answered with: `version` naming
  both versions for a body at another version, `too_large` for a control or
  session body past its bound, `too_many_owners` and `status_too_large`
  for a status past its bounds, and `bad_request` for anything else.
  """
  @spec refusal_for(read_error()) :: refusal()
  def refusal_for({:version, presented}) when is_integer(presented) and presented > 0,
    do: {:protocol_mismatch, @version, presented}

  def refusal_for({:version, _presented}), do: {:protocol_mismatch, @version, nil}

  def refusal_for({:too_large, what, _bytes, _max}) when what in [:control, :session],
    do: :too_large

  def refusal_for({:too_large, :status_answer, _bytes, _max}), do: :status_too_large
  def refusal_for({:too_many, :owners, _count, _max}), do: :too_many_owners
  def refusal_for(_error), do: :bad_request

  @doc "Why a body did not read, as a sentence."
  @spec describe(read_error()) :: String.t()
  def describe(:not_json), do: "the body is not a JSON object"
  def describe({:version, nil}), do: "the body names no protocol version"

  def describe({:version, presented}),
    do: "the body speaks protocol #{inspect(presented)}, not #{@version}"

  def describe({:unknown_type, type}), do: "#{inspect(type)} is not a message type"
  def describe({:unknown_field, name}), do: "#{name} is not a field of this message"
  def describe({:missing_field, name}), do: "#{name} is required"
  def describe({:invalid_field, name}), do: "#{name} is not of the form this message takes"

  def describe({:too_large, :command, bytes, max}),
    do: "a command is #{bytes} bytes; at most #{max} are accepted"

  def describe({:too_large, :line, bytes, max}),
    do: "a line is #{bytes} bytes; at most #{max} are accepted"

  def describe({:too_large, :chunk, bytes, max}),
    do: "an input is #{bytes} bytes; at most #{max} are accepted"

  def describe({:too_large, what, bytes, max}),
    do: "the #{what} body is #{bytes} bytes; at most #{max} are read"

  def describe({:too_many, what, count, max}),
    do: "the message names #{count} #{what}; at most #{max} are accepted"

  def describe({:out_of_range, name, value, max}),
    do: "#{name} is #{value}; at most #{max} is accepted"

  def describe({:duplicate, name}), do: "#{name} is named twice"
  def describe({:vault_reference, name}), do: "#{name} names a vault reference"

  def describe({:reserved_env_name, name}),
    do: "#{name} is a variable name no program may define"

  # ————— masking —————

  @doc """
  `value` with every one of `secrets` replaced, in every string of it and
  every map key, recursively. Each secret is replaced whole and, for a
  scheme-prefixed value (`Bearer <token>`), as its last space-separated
  part; a value or part under eight bytes is not replaced. Longer values
  are replaced first, so one containing another is replaced whole.
  """
  @spec mask(term(), [String.t()]) :: term()
  def mask(value, secrets) when is_list(secrets), do: replace(value, masked_values(secrets))

  defp masked_values(secrets) do
    secrets
    |> Enum.flat_map(fn secret when is_binary(secret) ->
      [secret, secret |> String.split(" ") |> List.last()]
    end)
    |> Enum.filter(&(byte_size(&1) >= @min_masked_bytes))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp replace(value, []), do: value

  defp replace(text, secrets) when is_binary(text),
    do: Enum.reduce(secrets, text, &String.replace(&2, &1, @mask_marker))

  defp replace(list, secrets) when is_list(list), do: Enum.map(list, &replace(&1, secrets))

  defp replace(%{} = map, secrets) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {replace(key, secrets), replace(value, secrets)} end)

  defp replace(value, _secrets), do: value

  @typedoc """
  A terminal session's masker: its owner's credential values and the bytes
  of the output it holds back. It holds credentials: nothing shows it.
  """
  @opaque masker :: %{
            values: [binary()],
            pattern: term(),
            longest: non_neg_integer(),
            firsts: MapSet.t(),
            held: binary()
          }

  @doc "A masker of `secrets` with nothing held: one per terminal session, for its life."
  @spec masker([String.t()]) :: masker()
  def masker(secrets) when is_list(secrets) do
    values = masked_values(secrets)

    %{
      values: values,
      pattern: if(values != [], do: :binary.compile_pattern(values)),
      longest: values |> Enum.map(&byte_size/1) |> Enum.max(fn -> 0 end),
      firsts: MapSet.new(values, &:binary.first/1),
      held: ""
    }
  end

  @doc """
  The next bytes of a terminal's output, masked: every credential value
  they complete replaced with `[REDACTED]`, as `mask/2` replaces it, and
  the end of them that begins one held back until later bytes settle it.
  Answers the bytes to release, possibly none, and the masker.
  """
  @spec mask_chunk(masker(), binary()) :: {binary(), masker()}
  def mask_chunk(%{values: []} = masker, bytes) when is_binary(bytes), do: {bytes, masker}

  def mask_chunk(masker, bytes) when is_binary(bytes) do
    {released, held} = release(masker.held <> bytes, masker, [])
    {IO.iodata_to_binary(released), %{masker | held: held}}
  end

  @doc """
  What a masker still holds when its terminal's output ends: nothing, or
  `[REDACTED]` in place of a credential value's beginning, which is never
  released.
  """
  @spec mask_end(masker()) :: binary()
  def mask_end(%{held: ""}), do: ""
  def mask_end(_masker), do: @mask_marker

  # Leftmost, and longest at one position, every value whose occurrence
  # starts before the held end is replaced; the held end is the longest
  # suffix that is a proper prefix of a value, so no value it begins can be
  # released in part.
  defp release(buffer, masker, acc) do
    hold = hold_from(buffer, masker)

    case :binary.match(buffer, masker.pattern) do
      {at, length} when at < hold ->
        rest = binary_part(buffer, at + length, byte_size(buffer) - at - length)
        release(rest, masker, [acc, binary_part(buffer, 0, at), @mask_marker])

      _ ->
        {[acc, binary_part(buffer, 0, hold)], binary_part(buffer, hold, byte_size(buffer) - hold)}
    end
  end

  defp hold_from(buffer, masker) do
    size = byte_size(buffer)
    from = max(size - masker.longest + 1, 0)

    Enum.find(from..(size - 1)//1, size, fn at ->
      MapSet.member?(masker.firsts, :binary.at(buffer, at)) and
        begins_value?(binary_part(buffer, at, size - at), masker.values)
    end)
  end

  defp begins_value?(tail, values) do
    length = byte_size(tail)

    Enum.any?(values, fn value ->
      byte_size(value) > length and binary_part(value, 0, length) == tail
    end)
  end

  # ————— reading —————

  defp admit(bytes, _what, max) when bytes <= max, do: :ok
  defp admit(bytes, what, max), do: {:error, {:too_large, what, bytes, max}}

  defp object(text) do
    case Jason.decode(text) do
      {:ok, %{} = wire} -> {:ok, wire}
      _ -> {:error, :not_json}
    end
  end

  defp current_version(%{"version" => @version}), do: :ok
  defp current_version(wire), do: {:error, {:version, wire["version"]}}

  defp exact(wire, names, at), do: exact(wire, names, [], at)

  # Exactly the named fields, and the optional ones present or absent:
  # anything else is refused before a value is read.
  defp exact(wire, names, optional, at) do
    cond do
      extra = Enum.find(Map.keys(wire) |> Enum.sort(), &(&1 not in names and &1 not in optional)) ->
        {:error, {:unknown_field, at <> extra}}

      missing = Enum.find(names, &(not is_map_key(wire, &1))) ->
        {:error, {:missing_field, at <> missing}}

      true ->
        :ok
    end
  end

  # Signed field text: the rule a header holds an owner's names to.
  defp field_text(wire, name, at) do
    value = wire[name]

    if MacEnvelope.valid_value?(:string, value),
      do: {:ok, value},
      else: {:error, {:invalid_field, at <> name}}
  end

  defp positive(wire, name, at) do
    value = wire[name]

    if is_integer(value) and value > 0 and MacEnvelope.valid_value?(:integer, value),
      do: {:ok, value},
      else: {:error, {:invalid_field, at <> name}}
  end

  defp count(wire, name, at) do
    value = wire[name]

    if MacEnvelope.valid_value?(:integer, value),
      do: {:ok, value},
      else: {:error, {:invalid_field, at <> name}}
  end

  # An optional member: absent is `nil`; a present one, `null` included,
  # must read as its form.
  defp optional(wire, name, read) do
    if is_map_key(wire, name), do: read.(wire[name]), else: {:ok, nil}
  end

  defp positive_value(value, at) do
    if is_integer(value) and value > 0 and MacEnvelope.valid_value?(:integer, value),
      do: {:ok, value},
      else: {:error, {:invalid_field, at}}
  end

  defp home_id_value(value),
    do: if(home_id?(value), do: {:ok, value}, else: {:error, {:invalid_field, "home_id"}})

  defp count_value(value, at),
    do:
      if(MacEnvelope.valid_value?(:integer, value),
        do: {:ok, value},
        else: {:error, {:invalid_field, at}}
      )

  defp text_value(value, _at) when is_binary(value), do: {:ok, value}
  defp text_value(_value, at), do: {:error, {:invalid_field, at}}

  defp boolean(wire, name, at) do
    case wire[name] do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, {:invalid_field, at <> name}}
    end
  end

  defp roster(wire, name, roster, at) do
    value = wire[name]

    case Enum.find(roster, &(is_binary(value) and Atom.to_string(&1) == value)) do
      nil -> {:error, {:invalid_field, at <> name}}
      atom -> {:ok, atom}
    end
  end

  defp text(wire, name, at) do
    case wire[name] do
      value when is_binary(value) -> {:ok, value}
      _ -> {:error, {:invalid_field, at <> name}}
    end
  end

  defp list(wire, name, what, max, read) do
    case wire[name] do
      list when is_list(list) and length(list) <= max ->
        list
        |> Enum.with_index()
        |> reduce_ok(nil, fn {entry, index}, nil ->
          with {:ok, item} <- read.(entry, "#{name}[#{index}]"), do: {:ok, item, nil}
        end)

      list when is_list(list) ->
        {:error, {:too_many, what, length(list), max}}

      _ ->
        {:error, {:invalid_field, name}}
    end
  end

  # Reads each entry with `fun`, which answers `{:ok, item, acc}` or an
  # error; the items in order, or the first error.
  defp reduce_ok(entries, acc, fun) do
    Enum.reduce_while(entries, {:ok, [], acc}, fn entry, {:ok, items, acc} ->
      case fun.(entry, acc) do
        {:ok, item, acc} -> {:cont, {:ok, [item | items], acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items, _acc} -> {:ok, Enum.reverse(items)}
      {:error, _} = error -> error
    end
  end

  # A program that loads no packs carries no `packs` member.
  defp packs_flag(%{programs: programs} = message) when is_list(programs),
    do: %{message | programs: Enum.map(programs, &packs_flag/1)}

  defp packs_flag(%{packs: false} = program), do: Map.delete(program, :packs)
  defp packs_flag(message), do: message

  # A terminal's bytes travel as standard base64.
  defp base64(map, key) do
    case map do
      %{^key => bytes} when is_binary(bytes) -> %{map | key => Base.encode64(bytes)}
      _other -> map
    end
  end

  # A typed message or answer as its wire map: atom keys and atom values as
  # strings, booleans as they are, and a member whose value is `nil` absent.
  defp wire(%{} = map) when not is_struct(map),
    do: for({key, value} <- map, value != nil, into: %{}, do: {to_string(key), wire(value)})

  defp wire(list) when is_list(list), do: Enum.map(list, &wire/1)

  defp wire(atom) when is_atom(atom) and atom not in [nil, true, false],
    do: Atom.to_string(atom)

  defp wire(value), do: value
end
