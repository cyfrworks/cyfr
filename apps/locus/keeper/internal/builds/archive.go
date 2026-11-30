// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"archive/tar"
	"bytes"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/pathsafety"
)

// The tar streams a build's sources enter it in and its outputs leave it
// in (Locus.Archive). A source archive is built whole in memory (pack): it
// is bounded by the request that carries it. An output archive is read as
// it arrives (archiveReader), and nothing of it is kept but the part of a
// header not yet whole.
//
// An output archive is written by the build and is untrusted, so it is
// read here by rules of its own, never by archive/tar, which applies an
// extended header's name and size: only its regular files are read; each
// name must be a safe relative path (pathsafety) of valid UTF-8; no more of
// them than the reader's bound; every header must carry its own checksum;
// and each file's size is known from its header before any of its bytes
// are handed on. The archive is ustar (names of at most 255 bytes, no
// extended headers), as the build writes it; an entry that is neither a
// regular file nor a directory is skipped, and named so. No extended
// header is ever applied: a PAX or GNU entry is one such skipped entry.

// block is a tar record's block.
const block = 512

// pack is a tar archive of files, in byte order of path, as
// Locus.Archive.pack/1 makes one: each a regular file of mode 0644, owned
// by uid and gid 0, of the time it was packed, and no directory entry. A
// name is written in ustar where it is ASCII and fits the name field's 100
// bytes, or splits at the last slash of its first 156 bytes into a prefix
// of at most 155 and a name of at most 100 (archive/tar's rule), and with
// a PAX header otherwise, every name not ASCII among them. :erl_tar splits
// at the last slash alone, so the two write different headers for some
// ASCII names of 101 to 256 bytes; and where two or more folders join to
// exactly 156 bytes, :erl_tar writes all of them into the 155-byte prefix,
// and the build's tar extracts its file one character short in its last
// folder. The build's tar extracts this writer's archives at the names
// given (TestPackedSourcesExtractAsTheBuildsTarExtractsThem), and refuses
// a PAX record whose stated length is one byte short, which :erl_tar
// writes for some names that are not ASCII.
func pack(files map[string][]byte) ([]byte, error) {
	var buf bytes.Buffer
	w := tar.NewWriter(&buf)
	// The whole second it was packed in, as :erl_tar writes it: the writer
	// rounds a time to the nearest second, and a source stamped in the
	// future makes the build's tar warn into the build's log.
	now := time.Now().Truncate(time.Second)
	paths := make([]string, 0, len(files))
	for path := range files {
		paths = append(paths, path)
	}
	slices.Sort(paths)
	for _, path := range paths {
		content := files[path]
		h := &tar.Header{Typeflag: tar.TypeReg, Name: path, Size: int64(len(content)), Mode: 0o644, ModTime: now}
		if err := w.WriteHeader(h); err != nil {
			return nil, &packFailed{path: path}
		}
		if _, err := w.Write(content); err != nil {
			return nil, &packFailed{path: path}
		}
	}
	if err := w.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// packFailed is a source that cannot be a file of the archive.
type packFailed struct{ path string }

func (p *packFailed) Error() string { return "builds: a source cannot be a file of the archive" }

// ————— an output archive, as it arrives —————

// eventKind is what reading a piece of an output archive found.
type eventKind int

const (
	// eventFile: a regular file begun, its name and size.
	eventFile eventKind = iota + 1
	// eventData: a piece of its bytes, a slice of the bytes read.
	eventData
	// eventFileEnd: its end.
	eventFileEnd
	// eventSkipped: an entry that is not read, by its name.
	eventSkipped
)

// archiveEvent is one thing reading found, in order.
type archiveEvent struct {
	kind eventKind
	name string
	size uint64
	data []byte
}

// refusalKind is why an output archive is refused.
type refusalKind int

const (
	// tooManyFiles: more regular files than the reader's bound.
	tooManyFiles refusalKind = iota + 1
	// unsafePath: a regular file's name is empty, no UTF-8 or unsafe.
	unsafePath
	// unreadable: a header's checksum or a field is not one, or the
	// archive was cut short.
	unreadable
)

// archiveRefusal is an output archive refused.
type archiveRefusal struct {
	kind refusalKind
	max  int
}

func (r *archiveRefusal) Error() string { return "builds: the output archive is refused" }

// where an archiveReader is: before a header, inside an entry's bytes,
// inside its padding, or past the end.
type where int

const (
	atHeader where = iota
	atData
	atPad
	atEnd
)

// archiveReader reads an output archive of at most maxFiles regular files
// as it arrives (Locus.Archive.reader/1).
type archiveReader struct {
	maxFiles int
	files    int
	header   []byte
	at       where
	left     uint64 // the entry's bytes, or the padding's, still to come
	pad      uint64 // the entry's padding, once its bytes are read
	regular  bool   // the entry's bytes are a regular file's
	seen     bool   // a byte of the archive came
}

func newArchiveReader(maxFiles int) *archiveReader {
	return &archiveReader{maxFiles: maxFiles}
}

// read is the events the next bytes of the archive make, each data event a
// slice of b. A refusal answers no event of b: the archive is refused
// there, whatever came before it in b.
func (r *archiveReader) read(b []byte) ([]archiveEvent, *archiveRefusal) {
	if len(b) > 0 {
		r.seen = true
	}
	var events []archiveEvent
	for len(b) > 0 {
		switch r.at {
		case atEnd:
			// What follows the end block is the record's padding: nothing
			// is read.
			return events, nil
		case atHeader:
			need := block - len(r.header)
			if len(b) < need {
				r.header = append(r.header, b...)
				return events, nil
			}
			whole := append(r.header, b[:need]...)
			r.header = nil
			b = b[need:]
			var err *archiveRefusal
			if events, err = r.headerOf(whole, events); err != nil {
				return nil, err
			}
		case atData:
			take := min(r.left, uint64(len(b)))
			if r.regular && take > 0 {
				events = append(events, archiveEvent{kind: eventData, data: b[:take]})
			}
			b = b[take:]
			r.left -= take
			if r.left == 0 {
				if r.regular {
					events = append(events, archiveEvent{kind: eventFileEnd})
				}
				r.at, r.left = atPad, r.pad
				if r.left == 0 {
					r.at = atHeader
				}
			}
		case atPad:
			skip := min(r.left, uint64(len(b)))
			b = b[skip:]
			r.left -= skip
			if r.left == 0 {
				r.at = atHeader
			}
		}
	}
	return events, nil
}

// ended is whether the archive read so far is whole: it reached its end
// block, or no byte of it came at all, which is an archive of no file.
func (r *archiveReader) ended() bool { return r.at == atEnd || !r.seen }

// headerOf reads one whole header block.
func (r *archiveReader) headerOf(h []byte, events []archiveEvent) ([]archiveEvent, *archiveRefusal) {
	// A block of zeros is the archive's end.
	if !slices.ContainsFunc(h, func(c byte) bool { return c != 0 }) {
		r.at = atEnd
		return events, nil
	}
	if !checksummed(h) {
		return nil, &archiveRefusal{kind: unreadable}
	}
	size, ok := octal(h[124:136])
	if !ok {
		return nil, &archiveRefusal{kind: unreadable}
	}
	name := nameOf(h)
	pad := (block - size%block) % block
	switch h[156] {
	case '0', 0:
		return r.regularOf(name, size, pad, events)
	case '5':
		r.skip(size, pad)
		return events, nil
	default:
		r.skip(size, pad)
		return append(events, archiveEvent{kind: eventSkipped, name: name}), nil
	}
}

// regularOf begins a regular file: within the bound, safely named, its
// bytes to come, or its end at once when it has none.
func (r *archiveReader) regularOf(name string, size, pad uint64, events []archiveEvent) ([]archiveEvent, *archiveRefusal) {
	switch {
	case r.files+1 > r.maxFiles:
		return nil, &archiveRefusal{kind: tooManyFiles, max: r.maxFiles}
	case !safeName(name):
		return nil, &archiveRefusal{kind: unsafePath}
	}
	r.files++
	events = append(events, archiveEvent{kind: eventFile, name: name, size: size})
	if size == 0 {
		r.at = atHeader
		return append(events, archiveEvent{kind: eventFileEnd}), nil
	}
	r.at, r.left, r.pad, r.regular = atData, size, pad, true
	return events, nil
}

// skip passes over an entry that is not read: its bytes, then its padding.
func (r *archiveReader) skip(size, pad uint64) {
	if size == 0 {
		r.at = atHeader
		return
	}
	r.at, r.left, r.pad, r.regular = atData, size, pad, false
}

func safeName(name string) bool {
	return name != "" && utf8.ValidString(name) && pathsafety.RelativePath(name) == ""
}

// checksummed is whether the header's checksum is its own: the sum of its
// bytes, its own field counted as spaces.
func checksummed(h []byte) bool {
	var sum uint64
	for i, c := range h {
		if i >= 148 && i < 156 {
			c = ' '
		}
		sum += uint64(c)
	}
	v, ok := octal(h[148:156])
	return ok && v == sum
}

// octal reads a numeric field as Locus.Archive does: the field up to its
// first NUL, trimmed of the whitespace Elixir's String.trim/1 trims, then
// Integer.parse/2 in base 8, which takes one optional sign and at least one
// octal digit and must take the whole, its value at least 0. A field in
// base 256 is none.
func octal(field []byte) (uint64, bool) {
	digits := string(field)
	if i := strings.IndexByte(digits, 0); i >= 0 {
		digits = digits[:i]
	}
	digits = trimElixir(digits)
	negative := false
	if digits != "" && (digits[0] == '+' || digits[0] == '-') {
		negative = digits[0] == '-'
		digits = digits[1:]
	}
	if digits == "" {
		return 0, false
	}
	var v uint64
	for i := 0; i < len(digits); i++ {
		c := digits[i]
		if c < '0' || c > '7' {
			return 0, false
		}
		// A field holds at most twelve digits, which no uint64 overflows.
		v = v<<3 | uint64(c-'0')
	}
	if negative && v != 0 {
		return 0, false
	}
	return v, true
}

// elixirSpace is the whitespace Elixir's String.trim/1 trims, as Elixir
// 1.20 answers it, code point by code point: Unicode's White_Space, the
// set Go's unicode.IsSpace answers too. It is written out so the reader
// rests on no other package's set, and a test holds it to Elixir's
// answer.
var elixirSpace = []rune{
	'\t', '\n', '\v', '\f', '\r', ' ', 0x85, 0xA0, 0x1680,
	0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
	0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
}

// trimElixir is s with the leading and trailing whitespace Elixir trims
// removed, each a whole UTF-8 character: a byte that begins none stops the
// trim, as it stops Elixir's.
func trimElixir(s string) string {
	for s != "" {
		r, n := utf8.DecodeRuneInString(s)
		if r == utf8.RuneError && n <= 1 || !slices.Contains(elixirSpace, r) {
			break
		}
		s = s[n:]
	}
	for s != "" {
		r, n := utf8.DecodeLastRuneInString(s)
		if r == utf8.RuneError && n <= 1 || !slices.Contains(elixirSpace, r) {
			break
		}
		s = s[:len(s)-n]
	}
	return s
}

// nameOf is an entry's name: ustar names a file as its prefix, a slash and
// its name, and an archive that is not ustar has no prefix. Each field ends
// at its first NUL.
func nameOf(h []byte) string {
	name := cstring(h[0:100])
	if string(h[257:262]) != "ustar" {
		return name
	}
	if prefix := cstring(h[345:500]); prefix != "" {
		return prefix + "/" + name
	}
	return name
}

func cstring(field []byte) string {
	if i := bytes.IndexByte(field, 0); i >= 0 {
		field = field[:i]
	}
	return string(field)
}

func (k refusalKind) String() string {
	switch k {
	case tooManyFiles:
		return "too_many_files"
	case unsafePath:
		return "unsafe_path"
	case unreadable:
		return "unreadable"
	}
	return fmt.Sprintf("refusal %d", int(k))
}
