// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The drawings of the scroll that every athanor begins with, as the build
// reads them (`drawings.mjs`).
declare module "drawings:" {
  const parts: import("./faces.ts").Parts;
  export default parts;
}
