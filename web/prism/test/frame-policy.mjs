// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import { readFile } from "node:fs/promises";

export const FRAME_POLICY = JSON.parse(await readFile(new URL("../../../contracts/vectors/frame_policy.json", import.meta.url), "utf8"));

/** Substitutes the deployed application folder for the vector's fixture folder. */
export const deploymentPath = (path, appPath) => path.replaceAll(FRAME_POLICY.at.application, appPath);

/** The exact policy expected at this home and application folder. */
export const applicationPolicy = (origin, appPath) =>
  deploymentPath(FRAME_POLICY.application_frame.content_security_policy, appPath).replaceAll(FRAME_POLICY.at.origin, origin);
