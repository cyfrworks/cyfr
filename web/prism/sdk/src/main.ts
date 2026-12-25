// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The script a frame's page runs before its own: it names the SDK `cyfr`.

import { connect } from "./cyfr.ts";

Object.defineProperty(window, "cyfr", { value: Object.freeze(connect(window)), enumerable: true });
