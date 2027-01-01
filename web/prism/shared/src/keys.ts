// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a key is, where the engines do not all say it alike.

/**
 * Whether it is Tab, wherever its person has that on their keyboard. WebKit on Linux, which the desktop app is there, has
 * no name for it while Shift is held (`Unidentified`), and its number alone says what it is.
 */
export const isTab = ({ key, keyCode }: Pick<KeyboardEvent, "key" | "keyCode">): boolean => key === "Tab" || (key === "Unidentified" && keyCode === 9);
