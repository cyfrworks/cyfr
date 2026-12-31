// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

/** The screen's posture, matching the breakpoint of the workspace's stylesheet. */
export type Posture = "desk" | "hand";

export const posture = (): Posture => innerWidth < 720 ? "hand" : "desk";
