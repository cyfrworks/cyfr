// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a lower ring may name. The catalog generates the lists, and a name
// that is on none of them is never forwarded: the operations and streams
// only the kernel may use (`kernel_only`) are on none.

import * as athanor from "./gen/allow/athanor.ts";
import * as channel from "./gen/allow/channel.ts";
import * as decision from "./gen/allow/decision.ts";
import * as door from "./gen/allow/door.ts";
import * as frame from "./gen/allow/frame.ts";
import * as invitation from "./gen/allow/invitation.ts";
import * as key from "./gen/allow/key.ts";
import * as message from "./gen/allow/message.ts";
import * as pairing from "./gen/allow/pairing.ts";
import * as run from "./gen/allow/run.ts";
import * as session from "./gen/allow/session.ts";
import * as settings from "./gen/allow/settings.ts";
import * as share from "./gen/allow/share.ts";
import * as shared_thread from "./gen/allow/shared_thread.ts";
import * as system from "./gen/allow/system.ts";
import * as thread from "./gen/allow/thread.ts";
import * as vault from "./gen/allow/vault.ts";

const families = [athanor, channel, decision, door, frame, invitation, key, message, pairing, run, session, settings, share, shared_thread, system, thread, vault];
const operations = new Set(families.flatMap((family) => family.operations));
const streams = new Set(families.flatMap((family) => family.streams));

/** Whether a lower ring may call `name`. */
export const mayCall = (name: string): boolean => operations.has(name);

/**
 * Whether a tincture's app may ask to do `name` as its person: the catalog's
 * `requestable` operations, a list of its own and no part of what the
 * application may call. The catalog marks none.
 */
const requestable: ReadonlySet<string> = new Set();
export const mayRequest = (name: string): boolean => requestable.has(name);

/** Whether a lower ring may read the stream `name`. */
export const mayRead = (name: string): boolean => streams.has(name);
