// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every operation and stream the application may name, with the words the
// catalog has for each. The catalog writes one file for each family.

import * as athanor from "./gen/athanor.ts";
import * as build from "./gen/build.ts";
import * as canvas from "./gen/canvas.ts";
import * as tile from "./gen/tile.ts";
import type * as tiles from "./gen/tiles.ts";
import * as channel from "./gen/channel.ts";
import * as crew from "./gen/crew.ts";
import * as decision from "./gen/decision.ts";
import * as door from "./gen/door.ts";
import * as entry from "./gen/entry.ts";
import * as feed from "./gen/feed.ts";
import * as file from "./gen/file.ts";
import * as invitation from "./gen/invitation.ts";
import * as memory from "./gen/memory.ts";
import * as message from "./gen/message.ts";
import * as note from "./gen/note.ts";
import * as pairing from "./gen/pairing.ts";
import * as program from "./gen/program.ts";
import * as registry from "./gen/registry.ts";
import * as run from "./gen/run.ts";
import type * as runs from "./gen/runs.ts";
import * as schedule from "./gen/schedule.ts";
import * as session from "./gen/session.ts";
import * as settings from "./gen/settings.ts";
import * as share from "./gen/share.ts";
import * as shared_thread from "./gen/shared_thread.ts";
import * as source from "./gen/source.ts";
import * as system from "./gen/system.ts";
import * as thread from "./gen/thread.ts";
import * as toolserver from "./gen/toolserver.ts";
import * as usage from "./gen/usage.ts";
import * as vault from "./gen/vault.ts";
import * as webhook from "./gen/webhook.ts";

export type Operations = athanor.Operations &
  build.Operations &
  canvas.Operations &
  tile.Operations &
  channel.Operations &
  crew.Operations &
  decision.Operations &
  door.Operations &
  entry.Operations &
  feed.Operations &
  file.Operations &
  invitation.Operations &
  memory.Operations &
  message.Operations &
  note.Operations &
  pairing.Operations &
  program.Operations &
  registry.Operations &
  run.Operations &
  schedule.Operations &
  session.Operations &
  settings.Operations &
  share.Operations &
  shared_thread.Operations &
  source.Operations &
  system.Operations &
  thread.Operations &
  toolserver.Operations &
  usage.Operations &
  vault.Operations &
  webhook.Operations;

export type Streams = canvas.Streams & tiles.Streams & feed.Streams & program.Streams & run.Streams & runs.Streams & thread.Streams;

export type Operation = Exclude<keyof Operations, "canvas.asset">;
export type Args<Name extends Operation> = Operations[Name]["args"];
export type Answer<Name extends Operation> = Operations[Name]["answer"];

/** What an operation did for a person: `changed` says that it did nothing, and only a turn is `asked`. */
export type Done<Name extends Operation> = Exclude<Answer<Name>, { asked: unknown } | { changed: unknown }>;

/** What an operation is called on a screen: its name, what it comes to, and each of its arguments. */
export interface Words {
  title: string;
  sentence?: string;
  labels: Record<string, string>;
}

export const families = {
  athanor,
  build,
  canvas,
  tile,
  channel,
  crew,
  decision,
  door,
  entry,
  feed,
  file,
  invitation,
  memory,
  message,
  note,
  pairing,
  program,
  registry,
  run,
  schedule,
  session,
  settings,
  share,
  shared_thread,
  source,
  system,
  thread,
  toolserver,
  usage,
  vault,
  webhook,
};

export function words(op: Operation): Words {
  const operations = families[op.slice(0, op.indexOf(".")) as keyof typeof families]?.operations;
  return (operations as Record<string, { words: Words }> | undefined)?.[op]?.words as Words;
}
