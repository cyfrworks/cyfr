// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A stylesheet, as the build hands its text to the script that adopts it.
declare module "*.css" {
  const text: string;
  export default text;
}

// Every module of a folder, in the order of their names, as the build gathers them.
declare module "gathered:*" {
  const modules: readonly import("./allow.ts").Lists[];
  export default modules;
}
