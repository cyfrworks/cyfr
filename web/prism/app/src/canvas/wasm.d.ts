// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A WebAssembly module, as the build hands its bytes to the script that holds it.
declare module "*.wasm" {
  const bytes: Uint8Array<ArrayBuffer>;
  export default bytes;
}
