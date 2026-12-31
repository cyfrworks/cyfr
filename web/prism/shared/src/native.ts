// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How a page of the desktop app reaches its host: a command it runs, and a
// channel it hands over with one to be told things by. The framework puts
// what this reads into the app's own pages and into no other. It is what
// Tauri's own scripts of the version `apps/prism/Cargo.toml` pins put there:
// who raises that version reads them again (`scripts/core.js`,
// `src/ipc/channel.rs`).

/** What of the framework's own is read here. */
interface Internals {
  invoke(command: string, args: Record<string, unknown>): Promise<unknown>;
  /** Keeps `heard` under a number that the host calls it by. */
  transformCallback(heard: (said: { index: number; message?: unknown; end?: true }) => void): number;
  unregisterCallback(number: number): void;
}

export interface Native {
  /** Runs one of the host's commands once it has answered the one before, and rejects with what the host says where it does not. */
  invoke(command: string, args: Record<string, unknown>): Promise<unknown>;
  /** A channel, as a command takes it: `heard` is told each message of it once, in the order the host said them. */
  channel(heard: (message: unknown) => void): string;
}

/** The host of this page, or nothing where a browser shows it. */
export function native(): Native | undefined {
  const internals = (globalThis as { __TAURI_INTERNALS__?: Internals }).__TAURI_INTERNALS__;
  if (!internals) return undefined;
  /** The host takes each command in a task of its own, so two that are run at once may reach it either way round. Each waits for the one before, whatever that came to: a page numbers what it asks, and the host takes no number after a higher one. */
  let before: Promise<unknown> = Promise.resolve();
  return {
    invoke(command, args) {
      const ran = before.then(() => internals.invoke(command, args));
      before = ran.catch(() => {});
      return ran;
    },
    channel(heard) {
      /** What came before its turn: a large message is fetched, and a small one that was said after it is here first. */
      const early = new Map<number, { message?: unknown; end?: true }>();
      let next = 0;
      const number = internals.transformCallback(({ index, ...said }) => {
        early.set(index, said);
        for (let turn; (turn = early.get(next)); ) {
          early.delete(next++);
          if (turn.end) return internals.unregisterCallback(number);
          // One that could not be taken holds up none after it, and is told of as any other fault is.
          const { message } = turn;
          queueMicrotask(() => heard(message));
        }
      });
      return `__CHANNEL__:${number}`;
    },
  };
}
