// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A stylesheet, as the build hands its text to the script that adopts it.
declare module "*.css" {
  const text: string;
  export default text;
}
