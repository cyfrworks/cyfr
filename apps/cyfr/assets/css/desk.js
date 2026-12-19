// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where the desk begins, for the stylesheets (`theme(--breakpoint-desk)`):
// the script's own number, in the pixels it measures the window in, so the
// two turn at one width whatever size a person reads text at.

import {HAND_BELOW_PX} from "../js/canvas/geometry.js"

export default {theme: {extend: {screens: {desk: `${HAND_BELOW_PX}px`}}}}
