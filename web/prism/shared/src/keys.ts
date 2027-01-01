// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a key is, where the engines do not all say it alike.

/**
 * Whether it is Tab. WebKit on Linux, which the desktop app is there, has no name for it while Shift is held
 * (`Unidentified`), and says its place alone. A key in that place that has another name is that one.
 */
export const isTab = ({ key, code }: Pick<KeyboardEvent, "key" | "code">): boolean => key === "Tab" || (key === "Unidentified" && code === "Tab");
