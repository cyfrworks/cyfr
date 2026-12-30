// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

export const fixtureId = (prefix: string, number: number) => `${prefix}_01a09fee-045b-770b-b745-${number.toString(16).padStart(12, "0")}`;
export const fixtureDigest = (number: number) => `sha256:${number.toString(16).padStart(64, "0")}`;
/** An id that was given at `at`, in milliseconds. */
export const idAt = (prefix: string, at: number) => `${prefix}_${at.toString(16).padStart(12, "0").replace(/^.{8}/, "$&-")}-770b-b745-a62792bb8798`;
