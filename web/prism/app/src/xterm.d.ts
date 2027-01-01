// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The one package names a module that it does not bring, and the other one that
// has no names of its own. These are the ones to be read.
declare module "@xterm/headless/lib-headless/xterm-headless.mjs" {
  export * from "@xterm/headless";
}
declare module "@xterm/addon-unicode11/lib/addon-unicode11.mjs" {
  import type { ITerminalAddon } from "@xterm/headless";
  export class Unicode11Addon implements ITerminalAddon {
    activate(terminal: unknown): void;
    dispose(): void;
  }
}
