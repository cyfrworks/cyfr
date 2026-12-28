// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The bridge on a native host: one command to post with, and one channel to
// hear on. An answer that carries bytes comes as one binary message of the
// channel, and is put back together here.

import { Channel, invoke, isTauri } from "@tauri-apps/api/core";

import type { Transport } from "../bridge.ts";

/** What a native host's page is given: one way to run a command, and a channel to hear on. */
export interface Native {
  invoke(command: string, args: Record<string, unknown>): Promise<unknown>;
  Channel: new () => { onmessage: (message: unknown) => void };
}

export function tauriTransport(): Transport | undefined {
  return isTauri() ? nativeTransport({ Channel, invoke }) : undefined;
}

/** A native host: one command to post with, and one channel to hear on. */
export function nativeTransport(native: Native): Transport {
  // A command is admitted asynchronously. Wait for admission before sending
  // the next message so the host sees request numbers in the order assigned.
  let sent = Promise.resolve();
  return {
    post: (message) => {
      const admitted = sent.then(async () => { await native.invoke("bridge_post", { message: JSON.stringify(message) }); });
      // The caller receives the command's rejection as Tauri gave it. The next post can proceed.
      sent = admitted.catch(() => {});
      return admitted;
    },
    listen: (heard) => {
      const channel = new native.Channel();
      channel.onmessage = (message) => heard(message instanceof ArrayBuffer ? carried(new Uint8Array(message)) : ArrayBuffer.isView(message) ? carried(new Uint8Array(message.buffer, message.byteOffset, message.byteLength)) : message);
      return native.invoke("bridge_listen", { channel }).then(() => {});
    },
  };
}

/**
 * A native answer that carries bytes, as one binary message: a four-byte
 * big-endian length, the JSON envelope with each `bytes` member written as
 * `{"$bytes": [offset, length]}`, then the bytes. Answers the envelope with
 * the bytes in their places, or nothing where it does not hold together.
 */
export function carried(message: Uint8Array): unknown {
  if (message.length < 4) return undefined;
  const length = new DataView(message.buffer, message.byteOffset, message.byteLength).getUint32(0);
  if (length > message.length - 4) return undefined;
  const bytes = message.subarray(4 + length);
  let whole = true;
  const placed = (value: unknown): unknown => {
    if (Array.isArray(value)) return value.map(placed);
    if (typeof value !== "object" || value === null) return value;
    const named = (value as { $bytes?: unknown }).$bytes;
    if (named === undefined) return Object.fromEntries(Object.entries(value).map(([key, within]) => [key, placed(within)]));
    const [offset, size] = Array.isArray(named) ? (named as unknown[]) : [];
    if (Object.keys(value).length !== 1 || !Number.isSafeInteger(offset) || !Number.isSafeInteger(size) || (offset as number) < 0 || (size as number) < 0 || (offset as number) + (size as number) > bytes.length) {
      whole = false;
      return undefined;
    }
    return bytes.slice(offset as number, (offset as number) + (size as number)).buffer;
  };
  try {
    const envelope = placed(JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(message.subarray(4, 4 + length))));
    return whole ? envelope : undefined;
  } catch {
    return undefined;
  }
}
