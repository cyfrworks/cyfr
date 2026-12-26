// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a frame may do is derived from its manifest, and nobody widens it.

fn wider(policy: compendium::FramePolicy) -> compendium::FramePolicy {
    compendium::FramePolicy {
        sandbox: "allow-scripts allow-same-origin",
        ..policy
    }
}

fn main() {}
