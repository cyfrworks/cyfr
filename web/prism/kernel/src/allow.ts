// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a lower ring may name. The catalog generates the lists, and a name
// that is on none of them is never forwarded: the operations and streams
// only the kernel may use (`kernel_only`) are on none.

import * as channel from "./gen/allow/channel.ts";
import * as frame from "./gen/allow/frame.ts";
import * as message from "./gen/allow/message.ts";
import * as run from "./gen/allow/run.ts";
import * as system from "./gen/allow/system.ts";
import * as thread from "./gen/allow/thread.ts";
import * as vault from "./gen/allow/vault.ts";

const families = [channel, frame, message, run, system, thread, vault];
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
