// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"archive/tar"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"
	"unicode/utf8"
)

// pieces are the sizes an archive is read in by the tests: one byte, a
// few, a block, either side of one, a frame and whole (0).
var pieces = []int{1, 7, 511, 512, 513, 65536, 0}

// readAll reads archive in pieces of size piece (0: whole) with a reader
// of at most maxFiles files: each file's bytes, the names skipped, whether
// it ended whole, or its refusal.
func readAll(t *testing.T, archive []byte, piece, maxFiles int) (files map[string][]byte, order, skipped []string, whole bool, refusal *archiveRefusal) {
	t.Helper()
	r := newArchiveReader(maxFiles)
	files = map[string][]byte{}
	var current string
	if piece == 0 {
		piece = max(len(archive), 1)
	}
	for i := 0; i < len(archive); i += piece {
		events, err := r.read(archive[i:min(i+piece, len(archive))])
		if err != nil {
			return files, order, skipped, false, err
		}
		for _, e := range events {
			switch e.kind {
			case eventFile:
				current = e.name
				files[current] = []byte{}
				order = append(order, current)
			case eventData:
				files[current] = append(files[current], e.data...)
			case eventSkipped:
				skipped = append(skipped, e.name)
			}
		}
	}
	return files, order, skipped, r.ended(), nil
}

// Packed sources read back to the same files, in pieces of any size
// (archive_test.exs:66). Their names fit ustar: one that does not, past
// its bytes or not ASCII, is written with a PAX header, which the build's
// tar applies (the next test) and the output archive's reader, which never
// applies one, skips.
func TestPackedSourcesReadBackToTheSameFilesInPiecesOfAnySize(t *testing.T) {
	random := make([]byte, 70_000)
	if _, err := rand.Read(random); err != nil {
		t.Fatal(err)
	}
	sources := map[string][]byte{
		"src/lib.rs":                      []byte("fn main() {}\n"),
		"empty.txt":                       {},
		"bin/blob":                        {0, 1, 2, 255, 254, 0},
		"big/random.bin":                  random,
		strings.Repeat("d/", 20) + "x.rs": []byte("deep"),
		strings.Repeat("p", 120) + "/n":   []byte("prefixed"),
	}
	archive, err := pack(sources)
	if err != nil {
		t.Fatal(err)
	}
	for _, piece := range pieces {
		files, order, skipped, whole, refusal := readAll(t, archive, piece, 500)
		if refusal != nil || !whole || len(skipped) != 0 {
			t.Fatalf("pieces of %d: refusal %v, whole %v, skipped %q", piece, refusal, whole, skipped)
		}
		if len(files) != len(sources) {
			t.Fatalf("pieces of %d: %d files, want %d", piece, len(files), len(sources))
		}
		for path, content := range sources {
			if !bytes.Equal(files[path], content) {
				t.Errorf("pieces of %d: %s read back as %d bytes, want %d", piece, path, len(files[path]), len(content))
			}
		}
		if !slices.IsSorted(order) {
			t.Errorf("pieces of %d: files in the order %q, not their paths' byte order", piece, order)
		}
	}
}

// The build's tar extracts the packed sources to the same files: names
// past ustar's 100 bytes among them, split into a prefix (folders that
// join to exactly 156 bytes too, whose file :erl_tar's archive puts one
// character short in its last folder) or with a PAX header where no split
// fits, and one not ASCII, :erl_tar's archive of which the build's tar
// refuses: its PAX record states a length one byte short.
func TestPackedSourcesExtractAsTheBuildsTarExtractsThem(t *testing.T) {
	tarPath, err := exec.LookPath("tar")
	if err != nil {
		t.Skip("no tar on PATH: the build's tar extracts the sources")
	}
	long := strings.Repeat("s", 200)
	// Two folders that join to exactly 156 bytes, and a name no slash splits.
	folders156 := strings.Repeat("x", 100) + "/" + strings.Repeat("y", 55) + "/" + strings.Repeat("z", 10)
	unsplit := strings.Repeat("a", 160) + "/b"
	sources := map[string][]byte{
		"src/lib.rs":                             []byte("pub fn f() {}\n"),
		"empty":                                  {},
		strings.Repeat("p", 150) + "/" + "n.txt": []byte("prefixed"),
		long + "/" + long + "/" + long + "/x.txt": []byte("past ustar"),
		"é/" + strings.Repeat("é", 60):            []byte("not ascii"),
		folders156:                                []byte("folders of 156 bytes"),
		unsplit:                                   []byte("no split"),
	}
	archive, err := pack(sources)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	cmd := exec.Command(tarPath, "-xf", "-")
	cmd.Dir = dir
	cmd.Stdin = bytes.NewReader(archive)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("tar -xf: %v: %s", err, out)
	}
	for path, content := range sources {
		got, err := os.ReadFile(filepath.Join(dir, path))
		if err != nil || !bytes.Equal(got, content) {
			t.Errorf("%s extracted as %q (%v), want %q", path, got, err, content)
		}
		info, err := os.Stat(filepath.Join(dir, path))
		if err == nil && info.Mode().Perm()&0o600 != 0o600 {
			t.Errorf("%s extracted with mode %v: its owner cannot read and write it", path, info.Mode())
		}
	}
}

// A source is stamped with the whole second it was packed in, never the
// next: at 600 ms into a second on a clock the test holds (the bubble's),
// the header's time is that second.
func TestASourceIsStampedWithTheSecondItWasPackedIn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		second := time.Now()
		// sleep-ok: the bubble's own clock, which moves 600 ms at once.
		time.Sleep(600 * time.Millisecond)
		if got := time.Since(second); second.Nanosecond() != 0 || got != 600*time.Millisecond {
			t.Fatalf("the bubble's clock is %v past %v", got, second)
		}
		archive, err := pack(map[string][]byte{"source.txt": []byte("x")})
		if err != nil {
			t.Fatal(err)
		}
		h, err := tar.NewReader(bytes.NewReader(archive)).Next()
		if err != nil {
			t.Fatal(err)
		}
		if !h.ModTime.Equal(second) {
			t.Errorf("stamped %v, packed at %v", h.ModTime.UTC(), time.Now().UTC())
		}
	})
}

// An empty output is an archive of no file, and bytes that are not a tar
// are refused (archive_test.exs:82).
func TestAnEmptyOutputIsAnArchiveOfNoFileAndBytesThatAreNoTarAreRefused(t *testing.T) {
	r := newArchiveReader(500)
	if events, err := r.read(nil); err != nil || len(events) != 0 || !r.ended() {
		t.Fatalf("no bytes: %v, %v, whole %v", events, err, r.ended())
	}
	garbage := bytes.Repeat([]byte("not a tar archive at all "), 30)
	if _, _, _, _, refusal := readAll(t, garbage, 0, 500); refusal == nil || refusal.kind != unreadable {
		t.Fatalf("garbage: %v, want unreadable", refusal)
	}
}

// An archive cut short is not whole (archive_test.exs:87).
func TestAnArchiveCutShortIsNotWhole(t *testing.T) {
	archive, err := pack(map[string][]byte{"dist/a": bytes.Repeat([]byte("a"), 2000)})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, _, whole, refusal := readAll(t, archive[:1024], 0, 500); refusal != nil || whole {
		t.Fatalf("cut short: whole %v, refusal %v", whole, refusal)
	}
}

// More regular files than the bound are refused before the next one's
// bytes (archive_test.exs:93).
func TestMoreRegularFilesThanTheBoundAreRefused(t *testing.T) {
	sources := map[string][]byte{}
	for i := range 5 {
		sources["dist/"+strconv.Itoa(i)] = []byte("x")
	}
	archive, err := pack(sources)
	if err != nil {
		t.Fatal(err)
	}
	_, _, _, _, refusal := readAll(t, archive, 512, 4)
	if refusal == nil || refusal.kind != tooManyFiles || refusal.max != 4 {
		t.Fatalf("five files under a bound of four: %v", refusal)
	}
}

// A name that climbs out of the output is refused, and a header whose
// checksum is not its own (archive_test.exs:98, :103).
func TestAClimbingNameAndABadChecksumAreRefused(t *testing.T) {
	climbing := tarOf(true, hdr{name: "dist/../../etc/passwd", data: []byte("root")})
	if _, _, _, _, refusal := readAll(t, climbing, 0, 500); refusal == nil || refusal.kind != unsafePath {
		t.Fatalf("a climbing name: %v", refusal)
	}
	good, err := pack(map[string][]byte{"dist/a": []byte("a")})
	if err != nil {
		t.Fatal(err)
	}
	good[10]++
	if _, _, _, _, refusal := readAll(t, good, 0, 500); refusal == nil || refusal.kind != unreadable {
		t.Fatalf("a header changed under its checksum: %v", refusal)
	}
}

// Symbolic links are not read, and are named among the skipped entries
// (archive_test.exs:109).
func TestSymbolicLinksAreNotReadAndAreNamedAsSkipped(t *testing.T) {
	archive := tarOf(true, hdr{name: "dist/index.html", data: []byte("<p>hi</p>")},
		hdr{name: "dist/link", typ: '2', link: "/etc/passwd"})
	files, _, skipped, whole, refusal := readAll(t, archive, 0, 500)
	if refusal != nil || !whole || len(files) != 1 || string(files["dist/index.html"]) != "<p>hi</p>" ||
		!slices.Equal(skipped, []string{"dist/link"}) {
		t.Fatalf("files %q, skipped %q, whole %v, refusal %v", files, skipped, whole, refusal)
	}
}

// Every code point Elixir's String.trim/1 trims is trimmed from a numeric
// field's ends, and no other: the list below is Elixir 1.20's answer over
// every code point (String.trim("a" <> <<cp::utf8>>) == "a").
func TestAFieldIsTrimmedOfExactlyElixirsWhitespace(t *testing.T) {
	elixir := []rune{0x9, 0xA, 0xB, 0xC, 0xD, 0x20, 0x85, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
		0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000}
	for r := rune(0); r <= utf8.MaxRune; r++ {
		if !utf8.ValidRune(r) {
			continue
		}
		trimmed := trimElixir("a"+string(r)) == "a" && trimElixir(string(r)+"a") == "a"
		if want := slices.Contains(elixir, r); trimmed != want {
			t.Errorf("U+%04X: trimmed %v, Elixir trims it %v", r, trimmed, want)
		}
	}
	if got := trimElixir("\xff 17 \xff"); got != "\xff 17 \xff" {
		t.Errorf("a byte that begins no character stops the trim: %q", got)
	}
}

// ————— hostile archives, read as Elixir's reader reads them —————

// hdr is one header block a test writes by hand, and the bytes after it.
type hdr struct {
	name, prefix, link string
	typ                byte   // the type flag; 0 is '0', see nulType
	nulType            bool   // the type flag is NUL, a regular file too
	size               string // the size field's text; "" is the data's length in octal
	sizeRaw            []byte // the size field's bytes, in place of size
	magic              string // "" is ustar's; "none" is no magic
	sum                int    // added to the header's checksum
	signedSum          bool   // the checksum is the signed sum of the bytes, as old tars wrote it
	data               []byte
	short              int // the bytes of data that follow the header, when fewer
}

func (h hdr) bytes() []byte {
	b := make([]byte, block)
	copy(b[0:100], h.name)
	copy(b[100:108], "0000644\x00")
	copy(b[108:116], "0000000\x00")
	copy(b[116:124], "0000000\x00")
	switch {
	case h.sizeRaw != nil:
		copy(b[124:136], h.sizeRaw)
	case h.size != "":
		copy(b[124:136], h.size)
	default:
		copy(b[124:136], fmt.Sprintf("%011o\x00", len(h.data)))
	}
	copy(b[136:148], "15000000000\x00")
	switch {
	case h.nulType:
		b[156] = 0
	case h.typ == 0:
		b[156] = '0'
	default:
		b[156] = h.typ
	}
	copy(b[157:257], h.link)
	switch h.magic {
	case "":
		copy(b[257:265], "ustar\x0000")
	case "none":
	default:
		copy(b[257:265], h.magic)
	}
	copy(b[345:500], h.prefix)
	sum := 0
	for i, c := range b {
		if i >= 148 && i < 156 {
			c = ' '
		}
		if h.signedSum {
			sum += int(int8(c))
		} else {
			sum += int(c)
		}
	}
	copy(b[148:156], fmt.Sprintf("%06o\x00 ", sum+h.sum))
	data := h.data
	if h.short > 0 {
		data = data[:h.short]
		return append(b, data...)
	}
	b = append(b, data...)
	return append(b, make([]byte, (block-len(data)%block)%block)...)
}

// tarOf is the headers and their bytes, and two end blocks where end.
func tarOf(end bool, hs ...hdr) []byte {
	var b []byte
	for _, h := range hs {
		b = append(b, h.bytes()...)
	}
	if end {
		b = append(b, make([]byte, 2*block)...)
	}
	return b
}

// pax is a PAX extended header's records.
func pax(records ...string) []byte {
	var b []byte
	for _, r := range records {
		// "%d %s\n", the length counting itself.
		n := len(r) + 3
		for len(strconv.Itoa(n))+len(r)+2 != n {
			n++
		}
		b = append(b, strconv.Itoa(n)+" "+r+"\n"...)
	}
	return b
}

// hostile is an archive an attacker's build could write: what Elixir's
// reader made of it is elixirSaid's.
type hostile struct {
	name    string
	archive []byte
}

// Every hostile archive is refused or read exactly as Elixir's reader
// (Locus.Archive) refuses or reads it, in every piece size: what it
// begins, hands, ends, skips, and whether it is whole. The expected
// summaries are Elixir's own output on the same bytes.
func TestEveryHostileArchiveIsReadAsElixirsReaderReadsIt(t *testing.T) {
	cases := hostileArchives()
	if len(cases) != len(elixirSaid) {
		t.Fatalf("%d hostile archives, and Elixir's answers for %d", len(cases), len(elixirSaid))
	}
	for _, h := range cases {
		said, ok := elixirSaid[h.name]
		if !ok {
			t.Errorf("%s: no answer of Elixir's", h.name)
			continue
		}
		for _, piece := range differentialPieces {
			want := said.all
			if w, ok := said.pieces[piece]; ok {
				want = w
			}
			got := summarize(h.archive, piece)
			if strings.HasPrefix(want, "sha256:") {
				sum := sha256.Sum256([]byte(got))
				got = "sha256:" + hex.EncodeToString(sum[:])
			}
			if got != want {
				t.Errorf("%s in pieces of %d:\n got  %s\n want %s", h.name, piece, got, want)
			}
		}
	}
}

// differentialPieces are the sizes both readers read the hostile archives
// in: a few bytes, a block, either side of one, and whole.
var differentialPieces = []int{7, 511, 512, 513, 0}

// summarize is what reading archive in pieces of piece found, as a text
// both readers' differential prints alike: each file begun ("F", its
// name in hex, its size), its bytes as their count and SHA-256 at its end
// or where the reading stopped ("D"), its end ("E"), each entry skipped
// ("S", its name in hex), then "WHOLE" or "CUT" for an archive whole or
// not, or "REFUSED" and the refusal's kind (with its bound), where the
// piece that was refused hands none of its events.
func summarize(archive []byte, piece int) string {
	r := newArchiveReader(500)
	var out []string
	var data []byte
	inFile := false
	flush := func() {
		if inFile {
			sum := sha256.Sum256(data)
			out = append(out, fmt.Sprintf("D %d %s", len(data), hex.EncodeToString(sum[:8])))
			data = nil
		}
	}
	if piece == 0 {
		piece = max(len(archive), 1)
	}
	for i := 0; i < len(archive); i += piece {
		events, refusal := r.read(archive[i:min(i+piece, len(archive))])
		if refusal != nil {
			flush()
			kind := "REFUSED " + refusal.kind.String()
			if refusal.kind == tooManyFiles {
				kind += " " + strconv.Itoa(refusal.max)
			}
			return strings.Join(append(out, kind), "; ")
		}
		for _, e := range events {
			switch e.kind {
			case eventFile:
				out = append(out, fmt.Sprintf("F %s %d", hex.EncodeToString([]byte(e.name)), e.size))
				inFile, data = true, nil
			case eventData:
				data = append(data, e.data...)
			case eventFileEnd:
				flush()
				inFile = false
				out = append(out, "E")
			case eventSkipped:
				out = append(out, "S "+hex.EncodeToString([]byte(e.name)))
			}
		}
	}
	flush()
	if r.ended() {
		out = append(out, "WHOLE")
	} else {
		out = append(out, "CUT")
	}
	return strings.Join(out, "; ")
}

func many(n int) []byte {
	hs := make([]hdr, n)
	for i := range hs {
		hs[i] = hdr{name: "dist/" + strconv.Itoa(i), data: []byte("x")}
	}
	return tarOf(true, hs...)
}

func hostileArchives() []hostile {
	three := []byte("abc")
	longName := "dist/" + strings.Repeat("l", 120)
	return []hostile{
		{name: "a_file", archive: tarOf(true, hdr{name: "dist/a", data: three})},
		{name: "checksum_off_by_one", archive: tarOf(true, hdr{name: "dist/a", data: three, sum: 1})},
		{name: "checksum_off_by_minus_one", archive: tarOf(true, hdr{name: "dist/a", data: three, sum: -1})},
		{name: "checksum_signed_with_high_bytes", archive: tarOf(true, hdr{name: "dist/\xc3\xa9\xc3\xa9", data: three, signedSum: true})},
		{name: "size_base_256", archive: tarOf(true, hdr{name: "dist/a", data: three, sizeRaw: []byte{0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3}})},
		{name: "size_negative", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "-3"})},
		{name: "size_minus_zero", archive: tarOf(true, hdr{name: "dist/a", size: "-0"})},
		{name: "size_with_a_plus", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "+3"})},
		{name: "size_with_trailing_garbage", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "3x"})},
		{name: "size_with_a_space_inside", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "0 3"})},
		{name: "size_in_spaces", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "  3  "})},
		{name: "size_after_a_no_break_space", archive: tarOf(true, hdr{name: "dist/a", data: three, size: " 3"})},
		{name: "size_after_a_zero_width_space", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "​3"})},
		{name: "size_empty", archive: tarOf(true, hdr{name: "dist/a", sizeRaw: []byte{0}})},
		{name: "size_nul_first", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "\x0000000000003"})},
		{name: "size_nul_inside_then_digits", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "3\x00 7"})},
		{name: "size_of_an_eight", archive: tarOf(true, hdr{name: "dist/a", data: three, size: "8"})},
		{name: "name_with_nul_inside", archive: tarOf(true, hdr{name: "dist/a\x00../../x", data: three})},
		{name: "name_not_utf8", archive: tarOf(true, hdr{name: "dist/\xff", data: three})},
		{name: "name_absolute", archive: tarOf(true, hdr{name: "/etc/passwd", data: three})},
		{name: "name_empty", archive: tarOf(true, hdr{name: "", data: three})},
		{name: "name_dots_at_the_top", archive: tarOf(true, hdr{name: "../x", data: three})},
		{name: "name_dots_one_down", archive: tarOf(true, hdr{name: "dist/../x", data: three})},
		{name: "name_dots_two_down", archive: tarOf(true, hdr{name: "dist/a/../../x", data: three})},
		{name: "name_dots_last", archive: tarOf(true, hdr{name: "dist/..", data: three})},
		{name: "name_one_dot", archive: tarOf(true, hdr{name: "./dist/a", data: three})},
		{name: "name_encoded_dots", archive: tarOf(true, hdr{name: "dist/%2e%2e/x", data: three})},
		{name: "name_three_dots", archive: tarOf(true, hdr{name: "dist/...", data: three})},
		{name: "name_backslash", archive: tarOf(true, hdr{name: "dist\\..\\x", data: three})},
		{name: "name_with_a_newline", archive: tarOf(true, hdr{name: "dist/a\nb", data: three})},
		{name: "name_doubled_slash", archive: tarOf(true, hdr{name: "dist//a", data: three})},
		{name: "prefix_joins_dots", archive: tarOf(true, hdr{prefix: "dist/..", name: "x", data: three})},
		{name: "prefix_absolute", archive: tarOf(true, hdr{prefix: "/abs", name: "dist/a", data: three})},
		{name: "prefix_safe", archive: tarOf(true, hdr{prefix: "dist", name: "a", data: three})},
		{name: "prefix_without_ustar_magic", archive: tarOf(true, hdr{prefix: "/abs", name: "dist/a", data: three, magic: "none"})},
		{name: "prefix_under_gnu_magic", archive: tarOf(true, hdr{prefix: "/abs", name: "dist/a", data: three, magic: "ustar  \x00"})},
		{name: "type_nul_is_regular", archive: tarOf(true, hdr{name: "dist/a", data: three, nulType: true})},
		{name: "hard_link", archive: tarOf(true, hdr{name: "dist/h", typ: '1', link: "/etc/passwd"}, hdr{name: "dist/a", data: three})},
		{name: "symbolic_link", archive: tarOf(true, hdr{name: "dist/s", typ: '2', link: "../../etc/passwd"}, hdr{name: "dist/a", data: three})},
		{name: "character_device", archive: tarOf(true, hdr{name: "dist/c", typ: '3'}, hdr{name: "dist/a", data: three})},
		{name: "block_device", archive: tarOf(true, hdr{name: "dist/b", typ: '4'}, hdr{name: "dist/a", data: three})},
		{name: "fifo", archive: tarOf(true, hdr{name: "dist/f", typ: '6'}, hdr{name: "dist/a", data: three})},
		{name: "contiguous_file", archive: tarOf(true, hdr{name: "dist/k", typ: '7', data: three})},
		{name: "directory_with_bytes", archive: tarOf(true, hdr{name: "dist/d/", typ: '5', data: three}, hdr{name: "dist/a", data: three})},
		{name: "directory_named_unsafe", archive: tarOf(true, hdr{name: "../d/", typ: '5'}, hdr{name: "dist/a", data: three})},
		{name: "skipped_entry_named_unsafe", archive: tarOf(true, hdr{name: "/etc/passwd", typ: '2'}, hdr{name: "dist/a", data: three})},
		{name: "pax_names_another_path_and_size", archive: tarOf(true,
			hdr{name: "PaxHeaders/a", typ: 'x', data: pax("path=../../etc/passwd", "size=999")},
			hdr{name: "dist/a", data: three})},
		{name: "pax_global", archive: tarOf(true, hdr{name: "pax_global_header", typ: 'g', data: pax("path=/etc")}, hdr{name: "dist/a", data: three})},
		{name: "gnu_long_name", archive: tarOf(true,
			hdr{name: "././@LongLink", typ: 'L', data: []byte(longName + "\x00")},
			hdr{name: longName[:100], data: three})},
		{name: "gnu_long_name_unsafe", archive: tarOf(true,
			hdr{name: "././@LongLink", typ: 'L', data: []byte("../../etc/passwd\x00")},
			hdr{name: "dist/a", data: three})},
		{name: "size_past_the_archives_end", archive: tarOf(false, hdr{name: "dist/a", data: bytes.Repeat([]byte("z"), 1000), short: 100})},
		{name: "no_end_block", archive: tarOf(false, hdr{name: "dist/a", data: three})},
		{name: "one_end_block", archive: append(tarOf(false, hdr{name: "dist/a", data: three}), make([]byte, block)...)},
		{name: "zero_block_then_more", archive: append(append(tarOf(false, hdr{name: "dist/a", data: three}), make([]byte, block)...),
			tarOf(true, hdr{name: "../../after", data: three})...)},
		{name: "a_header_cut_short", archive: append(tarOf(false, hdr{name: "dist/a", data: three}), hdr{name: "dist/b", data: three}.bytes()[:100]...)},
		{name: "file_of_no_bytes", archive: tarOf(true, hdr{name: "dist/empty"}, hdr{name: "dist/a", data: three})},
		{name: "files_at_the_bound", archive: many(500)},
		{name: "files_past_the_bound", archive: many(10_001)},
	}
}

// elixirSaid is what Locus.Archive made of each hostile archive, read in
// each of differentialPieces, as summarize prints it (a summary past 160
// bytes as "sha256:" and its SHA-256): Elixir 1.20.4's own output, by the
// differential run that read the same bytes with both readers. A case
// reads alike in every piece but where its pieces are named.
var elixirSaid = map[string]struct {
	all    string
	pieces map[int]string
}{
	"a_file":                          {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"a_header_cut_short":              {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; CUT"},
	"block_device":                    {all: "S 646973742f62; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"character_device":                {all: "S 646973742f63; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"checksum_off_by_minus_one":       {all: "REFUSED unreadable"},
	"checksum_off_by_one":             {all: "REFUSED unreadable"},
	"checksum_signed_with_high_bytes": {all: "REFUSED unreadable"},
	"contiguous_file":                 {all: "S 646973742f6b; WHOLE"},
	"directory_named_unsafe":          {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"directory_with_bytes":            {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"fifo":                            {all: "S 646973742f66; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"file_of_no_bytes":                {all: "F 646973742f656d707479 0; D 0 e3b0c44298fc1c14; E; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"files_at_the_bound":              {all: "sha256:b6e54c6f7842dbf8ae2a977ed15501a11b5942a8b073423b1ad0b3881560a2a3"},
	"files_past_the_bound":            {"REFUSED too_many_files 500", map[int]string{7: "sha256:bde70a465a939e2e0c932ab7e856ef1dbb0829e89ef69837642ad954146054a7", 511: "sha256:bde70a465a939e2e0c932ab7e856ef1dbb0829e89ef69837642ad954146054a7", 512: "sha256:bde70a465a939e2e0c932ab7e856ef1dbb0829e89ef69837642ad954146054a7", 513: "sha256:bde70a465a939e2e0c932ab7e856ef1dbb0829e89ef69837642ad954146054a7"}},
	"gnu_long_name":                   {all: "sha256:018758d7b6859dbaff3b6cb89092d0f76309e2754b66ca1a2d8c51984bfb7ff6"},
	"gnu_long_name_unsafe":            {all: "S 2e2f2e2f404c6f6e674c696e6b; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"hard_link":                       {all: "S 646973742f68; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"name_absolute":                   {all: "REFUSED unsafe_path"},
	"name_backslash":                  {all: "REFUSED unsafe_path"},
	"name_dots_at_the_top":            {all: "REFUSED unsafe_path"},
	"name_dots_last":                  {all: "REFUSED unsafe_path"},
	"name_dots_one_down":              {all: "REFUSED unsafe_path"},
	"name_dots_two_down":              {all: "REFUSED unsafe_path"},
	"name_doubled_slash":              {all: "F 646973742f2f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"name_empty":                      {all: "REFUSED unsafe_path"},
	"name_encoded_dots":               {all: "REFUSED unsafe_path"},
	"name_not_utf8":                   {all: "REFUSED unsafe_path"},
	"name_one_dot":                    {all: "REFUSED unsafe_path"},
	"name_three_dots":                 {all: "F 646973742f2e2e2e 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"name_with_a_newline":             {all: "F 646973742f610a62 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"name_with_nul_inside":            {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"no_end_block":                    {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; CUT"},
	"one_end_block":                   {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"pax_global":                      {all: "S 7061785f676c6f62616c5f686561646572; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"pax_names_another_path_and_size": {all: "S 506178486561646572732f61; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"prefix_absolute":                 {all: "REFUSED unsafe_path"},
	"prefix_joins_dots":               {all: "REFUSED unsafe_path"},
	"prefix_safe":                     {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"prefix_under_gnu_magic":          {all: "REFUSED unsafe_path"},
	"prefix_without_ustar_magic":      {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"size_after_a_no_break_space":     {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"size_after_a_zero_width_space":   {all: "REFUSED unreadable"},
	"size_base_256":                   {all: "REFUSED unreadable"},
	"size_empty":                      {all: "REFUSED unreadable"},
	"size_in_spaces":                  {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"size_minus_zero":                 {all: "F 646973742f61 0; D 0 e3b0c44298fc1c14; E; WHOLE"},
	"size_nul_first":                  {all: "REFUSED unreadable"},
	"size_nul_inside_then_digits":     {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"size_negative":                   {all: "REFUSED unreadable"},
	"size_of_an_eight":                {all: "REFUSED unreadable"},
	"size_past_the_archives_end":      {all: "F 646973742f61 1000; D 100 bd7475717a88f13d; CUT"},
	"size_with_a_plus":                {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"size_with_a_space_inside":        {all: "REFUSED unreadable"},
	"size_with_trailing_garbage":      {all: "REFUSED unreadable"},
	"skipped_entry_named_unsafe":      {all: "S 2f6574632f706173737764; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"symbolic_link":                   {all: "S 646973742f73; F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"type_nul_is_regular":             {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
	"zero_block_then_more":            {all: "F 646973742f61 3; D 3 ba7816bf8f01cfea; E; WHOLE"},
}
