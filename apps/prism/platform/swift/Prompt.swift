// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import os

// What the system puts up for its person to answer. Each has a number, by
// which it is taken away again.

/// Whom a prompt tells once what came of it: its number, a word for the
/// answer, and the bytes of what came with it.
typealias Answered = @Sendable @convention(c) (UInt64, Int32, UnsafeRawPointer?, Int) -> Void

private let up = OSAllocatedUnfairLock<[UInt64: @Sendable () -> Void]>(initialState: [:])

/// Has `away` called once if the prompt `number` is taken away while it is up.
/// It is said before the prompt is put up, so that there is none that could
/// not be.
func puttingUp(_ number: UInt64, away: @escaping @Sendable () -> Void) {
  up.withLock { $0[number] = away }
}

/// Whether the prompt `number` was said to be put up, and not taken away since.
func isUp(_ number: UInt64) -> Bool {
  up.withLock { $0[number] != nil }
}

/// The prompt `number` was answered. It says whether anybody is to be told:
/// nobody is where it was taken away, or was answered before.
func isAnswered(_ number: UInt64) -> Bool {
  up.withLock { $0.removeValue(forKey: number) } != nil
}

/// Takes the prompt `number` away, where it is up.
@_cdecl("prism_prompt_end")
func promptEnd(_ number: UInt64) {
  up.withLock { $0.removeValue(forKey: number) }?()
}
