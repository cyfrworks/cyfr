// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An event stream (`text/event-stream`), read as it comes.

/// What has come of an event stream and is not a whole event yet. Whoever
/// reads it counts its bytes.
#[derive(Default)]
pub(super) struct Events {
    line: Vec<u8>,
    /// The data of the event that is under way, once it has a line of it.
    data: Option<Vec<u8>>,
    /// Whether the last line ended in a carriage return, which a line feed
    /// may still belong to.
    returned: bool,
}

impl Events {
    /// Takes the next `bytes`, and answers the data of each event that ended
    /// in them.
    pub(super) fn push(&mut self, bytes: &[u8]) -> Vec<Vec<u8>> {
        let mut ended = Vec::new();
        for &byte in bytes {
            let returned = std::mem::take(&mut self.returned);
            match byte {
                b'\n' if returned => {}
                b'\n' | b'\r' => {
                    self.returned = byte == b'\r';
                    if self.line.is_empty() {
                        ended.extend(self.data.take());
                    } else {
                        self.end_line();
                    }
                }
                _ => self.line.push(byte),
            }
        }
        ended
    }

    /// The data of the event the stream ended in the middle of: a server
    /// that hangs up behind its answer has given it.
    pub(super) fn finish(mut self) -> Option<Vec<u8>> {
        self.end_line();
        self.data
    }

    /// Every field but the data says how to read on, which nobody does.
    fn end_line(&mut self) {
        let line = std::mem::take(&mut self.line);
        let Some(value) = line.strip_prefix(b"data") else {
            return;
        };
        let value = match value {
            [] => value,
            [b':', b' ', value @ ..] | [b':', value @ ..] => value,
            _ => return,
        };
        match &mut self.data {
            Some(data) => {
                data.push(b'\n');
                data.extend(value);
            }
            None => self.data = Some(value.to_vec()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The events of `stream`, however it is cut.
    fn events(stream: &str) -> Vec<String> {
        let read = |size: usize| {
            let mut events = Events::default();
            let pieces = stream.as_bytes().chunks(size);
            let mut all: Vec<_> = pieces.flat_map(|piece| events.push(piece)).collect();
            all.extend(events.finish());
            let texts = all.into_iter().map(|data| String::from_utf8(data).unwrap());
            texts.collect::<Vec<_>>()
        };
        let whole = read(stream.len().max(1));
        for size in 1..stream.len() {
            assert_eq!(read(size), whole, "in pieces of {size}");
        }
        whole
    }

    #[test]
    fn an_event_is_its_data_whatever_ends_its_lines() {
        assert_eq!(events("data: one\n\ndata:two\n\n"), ["one", "two"]);
        assert_eq!(events("data: one\r\n\r\ndata: two\r\n\r\n"), ["one", "two"]);
        assert_eq!(events("data: one\r\rdata: two\r\r"), ["one", "two"]);
        assert_eq!(events("data: {\ndata: }\n\n"), ["{\n}"]);
        // A comment, a name and a number are no data, and neither is a field
        // that only begins so.
        let named = ": hello\nevent: message\nid: 7\nretry: 5\ndatum: x\ndata: one\n\n";
        assert_eq!(events(named), ["one"]);
        assert_eq!(events(": hello\n\nevent: ping\n\n"), [""; 0]);
        assert_eq!(events("data\n\n"), [""]);
        assert_eq!(events("data:  two spaces\n\n"), [" two spaces"]);
    }

    #[test]
    fn what_a_server_hung_up_behind_is_read_too() {
        assert_eq!(events("data: one\n\ndata: two"), ["one", "two"]);
        assert_eq!(events("data: one\n"), ["one"]);
        assert_eq!(events(""), [""; 0]);
    }
}
