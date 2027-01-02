// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a picture says of itself in its header: which of three kinds it is,
//! and how large. No pixel is decoded, and a file's name decides nothing.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Png,
    Jpeg,
    Webp,
}

impl Kind {
    pub const fn media_type(self) -> &'static str {
        match self {
            Self::Png => "image/png",
            Self::Jpeg => "image/jpeg",
            Self::Webp => "image/webp",
        }
    }
}

/// In pixels, and neither edge is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Picture {
    pub kind: Kind,
    pub width: u32,
    pub height: u32,
}

/// A picture of one of the three whose header is cut short or says nothing that
/// can be.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unreadable;

/// What `bytes` say they are, or none where they begin as no picture of the
/// three does.
pub fn read(bytes: &[u8]) -> Option<Result<Picture, Unreadable>> {
    let (kind, edges) = if let Some(rest) = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n") {
        (Kind::Png, png(rest))
    } else if let Some(rest) = bytes.strip_prefix(b"\xff\xd8") {
        (Kind::Jpeg, jpeg(rest))
    } else {
        let (_, rest) = take::<4>(bytes.strip_prefix(b"RIFF")?)?;
        rest.strip_prefix(b"WEBP")?;
        (Kind::Webp, webp(bytes))
    };
    let edges = edges.filter(|(width, height)| *width > 0 && *height > 0);
    let picture = edges.map(|(width, height)| Picture {
        kind,
        width,
        height,
    });
    Some(picture.ok_or(Unreadable))
}

/// The first `N` bytes, and what comes after them.
fn take<const N: usize>(bytes: &[u8]) -> Option<([u8; N], &[u8])> {
    bytes
        .split_first_chunk()
        .map(|(first, rest)| (*first, rest))
}

/// What the first chunk says, which is `IHDR`, of 13 bytes.
fn png(rest: &[u8]) -> Option<(u32, u32)> {
    let rest = rest.strip_prefix(b"\0\0\0\x0dIHDR")?;
    let (width, rest) = take(rest)?;
    let (height, rest) = take(rest)?;
    // Its depth, colour, compression, filter, interlace and checksum.
    take::<9>(rest)?;
    Some((u32::from_be_bytes(width), u32::from_be_bytes(height)))
}

/// What the header of the first frame says. The segments before it are
/// stepped over by their lengths.
fn jpeg(mut rest: &[u8]) -> Option<(u32, u32)> {
    loop {
        rest = rest.strip_prefix(b"\xff")?;
        // Any number of the same may come before a marker.
        let marker = loop {
            let ([byte], after) = take(rest)?;
            rest = after;
            if byte != 0xff {
                break byte;
            }
        };
        let (length, _) = take(rest)?;
        let length = usize::from(u16::from_be_bytes(length));
        let segment = rest.get(..length)?.get(2..)?;
        match marker {
            // Tables of codes and an extension, which are among the frames'.
            0xc4 | 0xc8 | 0xcc => {}
            0xc0..=0xcf => {
                let (_, sizes) = take::<1>(segment)?;
                let (height, sizes) = take(sizes)?;
                let (width, _) = take(sizes)?;
                let edge = |bytes| u32::from(u16::from_be_bytes(bytes));
                return Some((edge(width), edge(height)));
            }
            // A stuffed byte, a restart, another start or end, or pixels
            // before any frame said how large it is.
            0x00 | 0x01 | 0xd0..=0xda => return None,
            _ => {}
        }
        rest = &rest[length..];
    }
}

/// What the first chunk says, by which of the three it is.
fn webp(bytes: &[u8]) -> Option<(u32, u32)> {
    let (size, rest) = take(bytes.strip_prefix(b"RIFF")?)?;
    let size = usize::try_from(u32::from_le_bytes(size)).ok()?;
    let body = rest.get(..size)?.strip_prefix(b"WEBP")?;
    let (name, body) = take::<4>(body)?;
    let (size, body) = take(body)?;
    let chunk = body.get(..usize::try_from(u32::from_le_bytes(size)).ok()?)?;
    match &name {
        b"VP8 " => {
            let ([tag, _, _], rest) = take(chunk)?;
            let (width, rest) = take(rest.strip_prefix(b"\x9d\x01\x2a")?)?;
            let (height, _) = take(rest)?;
            // The two bits above each are how it is to be scaled.
            let edge = |bytes| u32::from(u16::from_le_bytes(bytes) & 0x3fff);
            (tag & 1 == 0).then(|| (edge(width), edge(height)))
        }
        b"VP8L" => {
            let (bits, _) = take(chunk.strip_prefix(b"\x2f")?)?;
            let bits = u32::from_le_bytes(bits);
            Some(((bits & 0x3fff) + 1, (bits >> 14 & 0x3fff) + 1))
        }
        b"VP8X" => {
            let (_, rest) = take::<4>(chunk)?;
            let ([a, b, c], rest) = take(rest)?;
            let ([d, e, f], _) = take(rest)?;
            let edge = |low, middle, high| u32::from_le_bytes([low, middle, high, 0]) + 1;
            Some((edge(a, b, c), edge(d, e, f)))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;

    use super::*;

    fn a_png(width: u32, height: u32) -> Vec<u8> {
        let mut bytes = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        bytes.extend(width.to_be_bytes());
        bytes.extend(height.to_be_bytes());
        bytes.extend([8, 6, 0, 0, 0, 1, 2, 3, 4]);
        bytes
    }

    /// An `APP0`, a table of codes whose bytes look like a frame's, and the
    /// frame.
    fn a_jpeg(frame: u8, width: u16, height: u16) -> Vec<u8> {
        let mut bytes = b"\xff\xd8\xff\xe0\0\x04\xff\xc0".to_vec();
        bytes.extend(b"\xff\xc4\0\x09\xff\xc0\0\x11\x08\0\x01");
        bytes.extend([0xff, 0xff, 0xff, frame, 0, 11, 8]);
        bytes.extend(height.to_be_bytes());
        bytes.extend(width.to_be_bytes());
        bytes.extend([1, 1, 0x11, 0]);
        bytes
    }

    fn a_webp(name: &[u8; 4], chunk: &[u8]) -> Vec<u8> {
        let mut body = [b"WEBP".as_slice(), name].concat();
        body.extend(u32::try_from(chunk.len()).unwrap().to_le_bytes());
        body.extend(chunk);
        let size = u32::try_from(body.len()).unwrap().to_le_bytes();
        [b"RIFF".as_slice(), &size, &body].concat()
    }

    fn each() -> [(Vec<u8>, Kind, u32, u32); 6] {
        let lossy = a_webp(b"VP8 ", b"\x10\0\0\x9d\x01\x2a\x80\x42\xe0\x01");
        let bits: u32 = (1_280 - 1) | (720 - 1) << 14 | 1 << 28;
        let lossless = a_webp(b"VP8L", &[&[0x2f], &bits.to_le_bytes()[..]].concat());
        let extended = a_webp(b"VP8X", &[0x10, 0, 0, 0, 0xff, 0x07, 0, 0, 0, 0]);
        [
            (a_png(640, 480), Kind::Png, 640, 480),
            (a_jpeg(0xc0, 800, 600), Kind::Jpeg, 800, 600),
            (a_jpeg(0xc2, 1, 65_535), Kind::Jpeg, 1, 65_535),
            (lossy, Kind::Webp, 640, 480),
            (lossless, Kind::Webp, 1_280, 720),
            (extended, Kind::Webp, 2_048, 1),
        ]
    }

    #[test]
    fn a_picture_says_what_it_is_and_how_large() {
        for (bytes, kind, width, height) in each() {
            let picture = Picture {
                kind,
                width,
                height,
            };
            assert_eq!(read(&bytes), Some(Ok(picture)));
        }
        let names = [Kind::Png, Kind::Jpeg, Kind::Webp].map(Kind::media_type);
        assert_eq!(names, ["image/png", "image/jpeg", "image/webp"]);
    }

    #[test]
    fn what_is_cut_short_or_is_something_else_is_no_picture() {
        for (bytes, kind, ..) in each() {
            // A frame's own list of components is not read.
            let whole = bytes.len() - if kind == Kind::Jpeg { 4 } else { 0 };
            // How many bytes say which kind it is.
            let named = match kind {
                Kind::Png => 8,
                Kind::Jpeg => 2,
                Kind::Webp => 12,
            };
            for length in 0..whole {
                let told = (length >= named).then_some(Err(Unreadable));
                assert_eq!(read(&bytes[..length]), told, "{kind:?} {length}");
            }
        }
        let none = [
            b"GIF89a\x01\0\x01\0\0\0\0".to_vec(),
            b"<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'/>".to_vec(),
            b"\xabKTX 20\xbb\r\n\x1a\n".to_vec(),
        ];
        for bytes in none {
            assert_eq!(read(&bytes), None, "{bytes:?}");
        }
        let unreadable = [
            a_png(0, 480),
            a_png(640, 0),
            // Its height is said after its pixels.
            a_jpeg(0xc0, 800, 0),
            // Its pixels come first.
            b"\xff\xd8\xff\xda\0\x04\0\0\xff\xc0\0\x0b\x08\0\x01\0\x01\x01\x01\x11\0".to_vec(),
            // A segment that is shorter than its own length.
            b"\xff\xd8\xff\xe0\0\0\xff\xe0\0\x01".to_vec(),
            // Not a frame that stands by itself.
            a_webp(b"VP8 ", b"\x11\0\0\x9d\x01\x2a\x80\x02\xe0\x01"),
            a_webp(b"ALPH", &[0; 16]),
        ];
        for bytes in unreadable {
            assert_eq!(read(&bytes), Some(Err(Unreadable)), "{bytes:?}");
        }
    }

    proptest! {
        #[test]
        fn nothing_that_is_read_ends_the_reader(
            picture in 0..6_usize,
            changed in proptest::collection::vec((0..64_usize, any::<u8>()), 0..8),
            more in proptest::collection::vec(any::<u8>(), 0..64),
        ) {
            let (mut bytes, ..) = each()[picture].clone();
            bytes.extend(more);
            for (at, byte) in changed {
                if let Some(held) = bytes.get_mut(at) {
                    *held = byte;
                }
            }
            if let Some(Ok(read)) = read(&bytes) {
                prop_assert!(read.width > 0 && read.height > 0);
            }
        }
    }
}
