// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;
use std::path::Path;

/// The mark a browser puts on what it saves, in a stream of the file's own:
/// it is of the zone of the internet.
pub fn came_from_elsewhere(path: &Path) -> io::Result<()> {
    let mut stream = path.as_os_str().to_owned();
    stream.push(":Zone.Identifier");
    std::fs::write(stream, "[ZoneTransfer]\r\nZoneId=3\r\n")
}
