// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Files as others make them, put together a byte at a time, so that a test
//! can make any one byte of them wrong. The same calls make the same bytes.

use serde_json::{Value, json};

/// A `.glb` as it is put together: what it says, and the bytes beside it.
#[derive(Clone)]
pub(super) struct Glb {
    pub(super) json: Value,
    pub(super) beside: Vec<u8>,
}

/// A square of two triangles that looks along Z, one metre on each edge.
const SQUARE: [f32; 12] = [0., 0., 0., 1., 0., 0., 1., 1., 0., 0., 1., 0.];
const TWO_TRIANGLES: [u16; 6] = [0, 1, 2, 0, 2, 3];

impl Glb {
    pub(super) fn empty() -> Self {
        Self {
            json: json!({ "asset": { "version": "2.0" } }),
            beside: Vec::new(),
        }
    }

    /// One square, whose node is called `plate`. Its points are accessor 0,
    /// what each looks along accessor 1, and their order accessor 2.
    pub(super) fn plate() -> Self {
        let mut file = Self::empty();
        let points = file.floats("VEC3", &SQUARE);
        let normals = file.floats("VEC3", &[0., 0., 1.].repeat(4));
        let order = file.shorts("SCALAR", &TWO_TRIANGLES);
        let attributes = json!({ "POSITION": points, "NORMAL": normals });
        file.add(
            "meshes",
            json!({ "primitives": [{ "attributes": attributes, "indices": order }] }),
        );
        file.add("nodes", json!({ "mesh": 0, "name": "plate" }));
        file.add("scenes", json!({ "nodes": [0] }));
        file
    }

    /// Puts `value` last in the list `name`, and answers its place.
    pub(super) fn add(&mut self, name: &str, value: Value) -> usize {
        let list = &mut self.json[name];
        if list.is_null() {
            *list = json!([]);
        }
        let list = list.as_array_mut().unwrap();
        list.push(value);
        list.len() - 1
    }

    /// Puts bytes beside the description, and answers their view's place.
    pub(super) fn view(&mut self, bytes: &[u8]) -> usize {
        self.beside.resize(self.beside.len().next_multiple_of(4), 0);
        let offset = self.beside.len();
        self.beside.extend(bytes);
        let view = json!({ "buffer": 0, "byteOffset": offset, "byteLength": bytes.len() });
        self.add("bufferViews", view)
    }

    fn list(&mut self, kind: u32, shape: &str, count: usize, bytes: &[u8]) -> usize {
        let view = self.view(bytes);
        let count = count / width(shape);
        self.add(
            "accessors",
            json!({ "bufferView": view, "componentType": kind, "count": count, "type": shape }),
        )
    }

    pub(super) fn floats(&mut self, shape: &str, values: &[f32]) -> usize {
        let bytes: Vec<u8> = values.iter().flat_map(|it| it.to_le_bytes()).collect();
        self.list(5126, shape, values.len(), &bytes)
    }

    pub(super) fn shorts(&mut self, shape: &str, values: &[u16]) -> usize {
        let bytes: Vec<u8> = values.iter().flat_map(|it| it.to_le_bytes()).collect();
        self.list(5123, shape, values.len(), &bytes)
    }

    pub(super) fn octets(&mut self, shape: &str, values: &[u8]) -> usize {
        self.list(5121, shape, values.len(), values)
    }

    /// A list of nothing but zeros, which no byte of the file holds.
    pub(super) fn zeros(&mut self, kind: u32, shape: &str, count: u64) -> usize {
        self.add(
            "accessors",
            json!({ "componentType": kind, "count": count, "type": shape }),
        )
    }

    pub(super) fn picture(&mut self, bytes: &[u8]) -> usize {
        let view = self.view(bytes);
        self.add("images", json!({ "bufferView": view }))
    }

    /// The file. Its description is written with its names in order.
    pub(super) fn done(&self) -> Vec<u8> {
        self.with_text(|text| text)
    }

    /// The file with its description changed as text, for what no value can
    /// say.
    pub(super) fn with_text(&self, change: impl FnOnce(String) -> String) -> Vec<u8> {
        let mut json = self.json.clone();
        if !self.beside.is_empty() && json["buffers"].is_null() {
            json["buffers"] = json!([{ "byteLength": self.beside.len() }]);
        }
        let value = prima::json::read(json.to_string().as_bytes()).unwrap();
        let text = change(prima::json::write(&value));
        container(2, text.as_bytes(), &self.beside)
    }
}

fn width(shape: &str) -> usize {
    match shape {
        "SCALAR" => 1,
        "VEC2" => 2,
        "VEC3" => 3,
        "VEC4" => 4,
        "MAT4" => 16,
        _ => panic!("{shape}"),
    }
}

/// A glTF container around a description and, where there are any, the bytes
/// beside it.
pub(super) fn container(version: u32, text: &[u8], beside: &[u8]) -> Vec<u8> {
    let chunk = |kind: &[u8; 4], bytes: &[u8], fill: u8| {
        let mut held = bytes.to_vec();
        held.resize(bytes.len().next_multiple_of(4), fill);
        [&length(&held).to_le_bytes(), kind.as_slice(), &held].concat()
    };
    let mut chunks = chunk(b"JSON", text, b' ');
    if !beside.is_empty() {
        chunks.extend(chunk(b"BIN\0", beside, 0));
    }
    let whole = length(&chunks) + 12;
    [
        b"glTF".as_slice(),
        &version.to_le_bytes(),
        &whole.to_le_bytes(),
        &chunks,
    ]
    .concat()
}

fn length(bytes: &[u8]) -> u32 {
    u32::try_from(bytes.len()).unwrap()
}

/// A picture that says it is as large as asked and holds no pixel.
pub(super) fn png_header(width: u32, height: u32) -> Vec<u8> {
    let mut header = b"IHDR".to_vec();
    header.extend(width.to_be_bytes());
    header.extend(height.to_be_bytes());
    header.extend([8, 2, 0, 0, 0]);
    [b"\x89PNG\r\n\x1a\n".as_slice(), &png_chunk(&header)].concat()
}

/// A picture of one colour.
pub(super) fn png(width: u32, height: u32, [r, g, b]: [u8; 3]) -> Vec<u8> {
    let row = [vec![0], [r, g, b].repeat(width as usize)].concat();
    let pixels = row.repeat(height as usize);
    let size = u16::try_from(pixels.len()).unwrap();
    // One block of pixels that are not packed.
    let mut packed = vec![0x78, 0x01, 0x01];
    packed.extend(size.to_le_bytes());
    packed.extend((!size).to_le_bytes());
    packed.extend(&pixels);
    let (low, high) = pixels.iter().fold((1_u32, 0_u32), |(low, high), byte| {
        let low = (low + u32::from(*byte)) % 65_521;
        (low, (high + low) % 65_521)
    });
    packed.extend((high << 16 | low).to_be_bytes());
    [
        png_header(width, height),
        png_chunk(&[b"IDAT".as_slice(), &packed].concat()),
        png_chunk(b"IEND"),
    ]
    .concat()
}

fn png_chunk(named: &[u8]) -> Vec<u8> {
    let sum = named.iter().fold(u32::MAX, |sum, byte| {
        (0..8).fold(sum ^ u32::from(*byte), |sum, _| {
            sum >> 1 ^ (0xedb8_8320 * (sum & 1))
        })
    });
    let length = length(named) - 4;
    [&length.to_be_bytes(), named, &(!sum).to_be_bytes()].concat()
}

/// A grey picture, 16 pixels by 8.
pub(super) fn jpeg() -> Vec<u8> {
    // A table of one code, of one bit, for nothing: no difference from the
    // block before, or the end of a block.
    let table = |class: u8| {
        let mut table = vec![0xff, 0xc4, 0, 20, class, 1];
        table.extend([0; 16]);
        table
    };
    let mut file = vec![0xff, 0xd8, 0xff, 0xdb, 0, 67, 0];
    file.extend([1; 64]);
    file.extend([0xff, 0xc0, 0, 11, 8, 0, 8, 0, 16, 1, 1, 0x11, 0]);
    file.extend(table(0x00));
    file.extend(table(0x10));
    file.extend([0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0]);
    // Two blocks of two codes, and ones to the end of the byte.
    file.extend([0b0000_1111, 0xff, 0xd9]);
    file
}

/// One pixel, without loss.
pub(super) fn webp() -> Vec<u8> {
    b"RIFF\x1a\0\0\0WEBPVP8L\x0d\0\0\0\x2f\0\0\0\x10\x07\x10\x11\x11\x88\x88\xfe\x07\0".to_vec()
}

/// What a KTX2 file says of itself, each member as it is unless a test makes
/// it something else.
pub(super) struct Ktx2 {
    pub(super) format: u32,
    pub(super) edges: (u32, u32),
    pub(super) depth: u32,
    pub(super) layers: u32,
    pub(super) faces: u32,
    pub(super) scheme: u32,
    pub(super) model: u8,
    /// How long what says how it is encoded is: 44 bytes for one sample, and
    /// 60 for one more, of alpha.
    pub(super) described: usize,
    pub(super) notes: Vec<(&'static str, &'static str)>,
    /// What its levels share.
    pub(super) shared: Vec<u8>,
    /// Each level's bytes, and how many they are once unpacked.
    pub(super) levels: Vec<(Vec<u8>, u64)>,
}

/// One block of UASTC, 4 pixels by 4 of one colour (its mode 8). After the
/// colour comes the ETC1 block nearest it, which is all that ETC1 and ETC2
/// are made from: each part of its base in five bits, and 29 taken from it,
/// as the first selector of the third table does.
const ORANGE: [u8; 16] = {
    let colour: u128 = 0b1_0111 | 0xd9 << 5 | 0x77 << 13 | 0x57 << 21 | 0xff << 29;
    let (whole, table) = (1 << 37, 2 << 38);
    let base = 30 << 43 | 18 << 48 | 14 << 53;
    (colour | whole | table | base).to_le_bytes()
};

impl Ktx2 {
    /// Plain UASTC with every level its edges can have, down to `levels`.
    pub(super) fn uastc(width: u32, height: u32, levels: u32) -> Self {
        let level = |level: u32| {
            let blocks = |edge: u32| (edge >> level).max(1).div_ceil(4) as usize;
            let bytes = ORANGE.repeat(blocks(width) * blocks(height));
            let size = bytes.len() as u64;
            (bytes, size)
        };
        Self {
            format: 0,
            edges: (width, height),
            depth: 0,
            layers: 0,
            faces: 1,
            scheme: 0,
            model: 166,
            described: 44,
            notes: vec![("KTXorientation", "rd"), ("KTXwriter", "canvas")],
            shared: Vec::new(),
            levels: (0..levels).map(level).collect(),
        }
    }

    /// The same under Zstandard: each level is a frame of one block that is
    /// kept as it is.
    pub(super) fn zstd(width: u32, height: u32, levels: u32) -> Self {
        let mut file = Self::uastc(width, height, levels);
        file.scheme = 2;
        for (bytes, _) in &mut file.levels {
            let size = length(bytes);
            // One segment, whose size is in one byte or in two.
            let mut frame = b"\x28\xb5\x2f\xfd".to_vec();
            match u8::try_from(size) {
                Ok(size) => frame.extend([0x20, size]),
                Err(_) => {
                    frame.push(0x60);
                    frame.extend(u16::try_from(size - 256).unwrap().to_le_bytes());
                }
            }
            frame.extend(&(size << 3 | 1).to_le_bytes()[..3]);
            frame.append(bytes);
            *bytes = frame;
        }
        file
    }

    /// ETC1S under BasisLZ: one block of 4 pixels by 4, of one colour.
    pub(super) fn basis() -> Self {
        // A table whose one code, of one bit, is for `symbol`.
        let table = |bits: &mut Bits, symbol: u32| {
            // How many symbols there are, then how long the codes are that
            // tell the lengths: by their fixed order, that for a length of
            // none is the 5th and that for one is the 19th.
            bits.put(symbol + 1, 14);
            bits.put(19, 5);
            for place in 0..19 {
                let is_told = place == 18 || place == 4 && symbol > 0;
                bits.put(u32::from(is_told), 3);
            }
            // A length of none for each symbol before it, and one for it.
            // Where nothing else is told, the one code is all zeros.
            bits.put(0, symbol);
            bits.put(u32::from(symbol > 0), 1);
        };
        // One colour: no difference from grey, by tables that tell nothing.
        let mut colours = Bits::default();
        for _ in 0..4 {
            table(&mut colours, 0);
        }
        colours.put(0, 1 + 1 + 3);
        // One way of picking among it: as it is written, all of the first.
        let mut picks = Bits::default();
        picks.put(0b100, 3);
        picks.put(0, 32);
        // The first block follows no other, which is what a 3 says.
        let mut tables = Bits::default();
        table(&mut tables, 3);
        for _ in 0..3 {
            table(&mut tables, 0);
        }
        tables.put(1, 13);
        let parts = [colours, picks, tables].map(|it| it.bytes);
        let mut shared = [1_u16, 1].map(u16::to_le_bytes).concat();
        for part in &parts {
            shared.extend(length(part).to_le_bytes());
        }
        shared.extend(0_u32.to_le_bytes());
        // Its one picture: no flag, its one slice, and none of alpha.
        for number in [0_u32, 0, 1, 0, 0] {
            shared.extend(number.to_le_bytes());
        }
        shared.extend(parts.concat());
        Self {
            scheme: 1,
            model: 163,
            shared,
            levels: vec![(vec![0], 0)],
            ..Self::uastc(4, 4, 1)
        }
    }

    /// The same with a slice of alpha beside that of its colours.
    pub(super) fn basis_with_alpha() -> Self {
        let mut file = Self::basis();
        // Where in the level the second slice is and how long, which is what
        // the first of its pictures says last.
        let said = 4 + 4 * 4 + 3 * 4;
        file.shared[said..said + 8].copy_from_slice(&[1_u32, 1].map(u32::to_le_bytes).concat());
        file.levels = vec![(vec![0, 0], 0)];
        file.described = 60;
        file
    }

    pub(super) fn done(&self) -> Vec<u8> {
        let notes: Vec<u8> = self
            .notes
            .iter()
            .flat_map(|(key, value)| {
                let note = format!("{key}\0{value}\0");
                let mut entry = length(note.as_bytes()).to_le_bytes().to_vec();
                entry.extend(note.as_bytes());
                entry.resize(entry.len().next_multiple_of(4), 0);
                entry
            })
            .collect();
        let bits = if self.scheme == 1 { 63 } else { 127 };
        let long = self.described as u32;
        let mut described = [long, 0, (long - 4) << 16 | 2]
            .map(u32::to_le_bytes)
            .concat();
        described.extend([self.model, 1, 2, 0, 3, 3, 0, 0]);
        described.extend([0; 8]);
        described.extend([0, 0, bits, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        described.extend([0xff; 4]);
        described.extend([bits + 1, 0, bits, 15, 0, 0, 0, 0, 0, 0, 0, 0]);
        described.extend([0xff; 4]);
        described.truncate(self.described);

        let described_at = 80 + 24 * self.levels.len();
        let noted_at = described_at + described.len();
        let shared_at = (noted_at + notes.len()).next_multiple_of(8);
        let packed: usize = self.levels.iter().map(|(bytes, _)| bytes.len()).sum();
        // The smallest level is first, and the largest ends the file.
        let mut end = (shared_at + self.shared.len()).next_multiple_of(16) + packed;
        let number = |at: usize| u32::try_from(at).unwrap();
        let place = |at: usize, bytes: &[u8]| if bytes.is_empty() { 0 } else { at };

        let mut file = b"\xabKTX 20\xbb\r\n\x1a\n".to_vec();
        for header in [
            self.format,
            1,
            self.edges.0,
            self.edges.1,
            self.depth,
            self.layers,
            self.faces,
            number(self.levels.len()),
            self.scheme,
            number(described_at),
            length(&described),
            number(place(noted_at, &notes)),
            length(&notes),
        ] {
            file.extend(header.to_le_bytes());
        }
        file.extend((place(shared_at, &self.shared) as u64).to_le_bytes());
        file.extend((self.shared.len() as u64).to_le_bytes());
        for (bytes, unpacked) in &self.levels {
            end -= bytes.len();
            for number in [end as u64, bytes.len() as u64, *unpacked] {
                file.extend(number.to_le_bytes());
            }
        }
        file.extend(described);
        file.extend(notes);
        file.resize(shared_at, 0);
        file.extend(&self.shared);
        file.resize(file.len().next_multiple_of(16), 0);
        for (bytes, _) in self.levels.iter().rev() {
            file.extend(bytes);
        }
        file
    }
}

/// Bits, the least of a byte first.
#[derive(Default)]
struct Bits {
    bytes: Vec<u8>,
    count: usize,
}

impl Bits {
    /// Puts the lowest `count` bits of `value`, the least first.
    fn put(&mut self, value: u32, count: u32) {
        for bit in 0..count {
            self.bytes.resize(self.count / 8 + 1, 0);
            let is_set = value.checked_shr(bit).unwrap_or(0) & 1 == 1;
            self.bytes[self.count / 8] |= u8::from(is_set) << (self.count % 8);
            self.count += 1;
        }
    }
}
