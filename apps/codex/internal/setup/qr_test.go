// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package setup

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/boombuler/barcode/qr"
)

// A link is drawn as a QR code a reader finds: a square of 21+4k modules,
// the three finder patterns dark-ringed in its top-left, top-right and
// bottom-left corners with their light separators, the timing patterns
// alternating between them, and the dark module beside the bottom-left
// finder; the image draws each dark module once, inside a light quiet
// zone, and carries none of the link's text.
func TestQRSVGDrawsAQRCodeOfTheLink(t *testing.T) {
	for _, link := range []string{
		"https://login.tailscale.com/a/1a2b3c4d5e6f",
		"https://login.tailscale.com/a/" + strings.Repeat("f", 120),
	} {
		m, err := qrModules(link)
		if err != nil {
			t.Fatal(err)
		}
		n := len(m)
		if n < 21 || (n-21)%4 != 0 {
			t.Fatalf("the code is %d modules wide", n)
		}
		for _, corner := range [][2]int{{0, 0}, {n - 7, 0}, {0, n - 7}} {
			for dy := -1; dy <= 7; dy++ {
				for dx := -1; dx <= 7; dx++ {
					x, y := corner[0]+dx, corner[1]+dy
					if x < 0 || y < 0 || x >= n || y >= n {
						continue
					}
					ring := max(abs(dx-3), abs(dy-3))
					if want := ring != 2 && ring != 4; m[y][x] != want {
						t.Fatalf("%q: the finder at %v has module (%d, %d) dark=%v", link, corner, x, y, m[y][x])
					}
				}
			}
		}
		for i := 8; i < n-8; i++ {
			if m[6][i] != (i%2 == 0) || m[i][6] != (i%2 == 0) {
				t.Fatalf("%q: the timing patterns break at %d", link, i)
			}
		}
		if !m[n-8][8] {
			t.Errorf("%q: the dark module is light", link)
		}
		svg, err := QRSVG(link)
		if err != nil {
			t.Fatal(err)
		}
		dark := 0
		for _, row := range m {
			for _, d := range row {
				if d {
					dark++
				}
			}
		}
		size := n + 2*quietZone
		if strings.Count(svg, "h1v1h-1z") != dark || !strings.Contains(svg, fmt.Sprintf(`viewBox="0 0 %d %d"`, size, size)) || !strings.Contains(svg, fmt.Sprintf("M%d %dh1v1h-1z", quietZone, quietZone)) {
			t.Errorf("%q: the image does not draw the %d dark modules inside the quiet zone:\n%s", link, dark, svg)
		}
		if strings.Contains(svg, "tailscale") || strings.Contains(svg, "<script") || strings.Contains(svg, "<text") {
			t.Errorf("%q: the image carries text of its own", link)
		}
	}
}

func abs(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

// A terminal's QR code is the same code as the image's, read back from
// its half blocks: a line per two module rows, a cell per module column,
// the quiet zone light all round, and each module light exactly where the
// code's is light, so a camera reads it as it reads the image. Text no
// code holds is refused.
func TestQRTextDrawsTheCodeWithAQuietZone(t *testing.T) {
	for _, text := range []string{"https://cyfr.example.com", "http://localhost:4000", "https://" + strings.Repeat("a", 60) + ".example.com"} {
		m, err := qrModules(text)
		if err != nil {
			t.Fatal(err)
		}
		drawn, err := QRText(text)
		if err != nil {
			t.Fatal(err)
		}
		size := len(m) + 2*quietZone
		lines := strings.Split(strings.TrimSuffix(drawn, "\n"), "\n")
		if !strings.HasSuffix(drawn, "\n") || len(lines) != (size+1)/2 {
			t.Fatalf("%q: %d lines for %d module rows", text, len(lines), size)
		}
		light := make([][]bool, len(lines)*2)
		for y, line := range lines {
			cells := []rune(line)
			if len(cells) != size {
				t.Fatalf("%q: line %d is %d cells, want %d", text, y, len(cells), size)
			}
			light[2*y], light[2*y+1] = make([]bool, size), make([]bool, size)
			for x, c := range cells {
				switch c {
				case '█':
					light[2*y][x], light[2*y+1][x] = true, true
				case '▀':
					light[2*y][x] = true
				case '▄':
					light[2*y+1][x] = true
				case ' ':
				default:
					t.Fatalf("%q: line %d draws %q", text, y, c)
				}
			}
		}
		for y := 0; y < size; y++ {
			for x := 0; x < size; x++ {
				want := true
				if mx, my := x-quietZone, y-quietZone; mx >= 0 && my >= 0 && mx < len(m) && my < len(m) {
					want = !m[my][mx]
				}
				if light[y][x] != want {
					t.Fatalf("%q: module (%d, %d) is light=%v, want %v", text, x, y, light[y][x], want)
				}
			}
		}
		// The row past an odd size is no module and draws nothing.
		if size%2 == 1 && slices.Contains(light[size], true) {
			t.Errorf("%q: the half row past the code is drawn", text)
		}
	}
	if _, err := QRText(strings.Repeat("x", 4000)); err == nil {
		t.Error("text no QR code holds is drawn")
	}
}

// A Linux console's font holds no half blocks, so no code is drawn there,
// and the address is shown as text alone; any other terminal draws it.
func TestQRTextDrawsNoCodeOnALinuxConsole(t *testing.T) {
	t.Setenv("TERM", "linux")
	if code, err := QRText("https://cyfr.example.com"); err == nil || code != "" {
		t.Fatalf("on a Linux console QRText drew %q, %v", code, err)
	}
	t.Setenv("TERM", "xterm-256color")
	if code, err := QRText("https://cyfr.example.com"); err != nil || code == "" {
		t.Fatalf("in a terminal emulator QRText drew %q, %v", code, err)
	}
}

// The QR code drawn in a terminal for a link decodes to the link's text,
// read from the drawing alone as a phone's reader reads it (readQR), and
// fits an 80-column terminal: the setup link, the longest text CYFR draws
// (about 340 bytes), whose code at M would be 81 columns, a link that only
// reaches, and a browser address.
func TestQRTextDecodesToTheSameText(t *testing.T) {
	reach := "cyfr://link/1/4000/tc" + strings.Repeat("Ab3_-x9Qk", 27) + "w"
	for _, text := range []string{
		reach + "/setup#" + strings.Repeat("0123456789abcdef", 4),
		reach,
		"https://cyfr.example.com",
	} {
		drawn, err := QRText(text)
		if err != nil {
			t.Fatal(err)
		}
		if width := len([]rune(strings.SplitN(drawn, "\n", 2)[0])); width > terminalColumns {
			t.Errorf("the code drawn for %d bytes is %d columns, wider than %d", len(text), width, terminalColumns)
		}
		got, err := readQR(drawnModules(t, drawn))
		if err != nil {
			t.Fatalf("the code drawn for %d bytes does not decode: %v", len(text), err)
		}
		if got != text {
			t.Errorf("the code drawn for\n %q\ndecodes to\n %q", text, got)
		}
	}
}

// tests/fixtures/link_code.json is cyfr's drawing of a setup link as long
// as a real one, which the CYFR app's code reader reads back (the
// chooser's test): each of its codes is the link's modules at that level,
// M as QRPath draws it for the app's Ways in and L as QRText draws it at a
// terminal, since the code at M is wider than one.
func TestTheLinkCodeVectorIsCyfrsDrawingOfItsLink(t *testing.T) {
	t.Setenv("TERM", "xterm-256color")
	var vector struct {
		Link  string `json:"link"`
		Codes []struct {
			Level   string   `json:"level"`
			Version int      `json:"version"`
			Rows    []string `json:"rows"`
		} `json:"codes"`
	}
	raw, err := os.ReadFile("../../../../tests/fixtures/link_code.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	rows := func(m [][]bool) []string {
		out := make([]string, len(m))
		for y, row := range m {
			for _, dark := range row {
				out[y] += map[bool]string{true: "1", false: "0"}[dark]
			}
		}
		return out
	}
	drawn := map[string][]string{}
	size, path, err := QRPath(vector.Link)
	if err != nil {
		t.Fatal(err)
	}
	m := make([][]bool, size-2*quietZone)
	for y := range m {
		m[y] = make([]bool, size-2*quietZone)
	}
	for _, at := range strings.Split(path, "z")[:strings.Count(path, "z")] {
		var x, y int
		if _, err := fmt.Sscanf(at, "M%d %dh1v1h-1", &x, &y); err != nil {
			t.Fatalf("QRPath drew %q", at)
		}
		m[y-quietZone][x-quietZone] = true
	}
	drawn["M"] = rows(m)
	text, err := QRText(vector.Link)
	if err != nil {
		t.Fatal(err)
	}
	drawn["L"] = rows(drawnModules(t, text))
	levels := map[string]qr.ErrorCorrectionLevel{"M": qr.M, "L": qr.L}
	if len(vector.Codes) != len(levels) {
		t.Fatalf("the vector holds %d codes", len(vector.Codes))
	}
	for _, code := range vector.Codes {
		m, err := qrModulesAt(vector.Link, levels[code.Level])
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(rows(m), code.Rows) || !slices.Equal(drawn[code.Level], code.Rows) || code.Version != (len(m)-17)/4 {
			t.Errorf("the vector's code at %s is not cyfr's drawing of its link", code.Level)
		}
	}
}

// drawnModules are the modules a terminal's QR code draws, dark true,
// inside its quiet zone: each character cell is two modules, its top and
// bottom halves, a light half drawn and a dark one left blank.
func drawnModules(t *testing.T, drawn string) [][]bool {
	t.Helper()
	lines := strings.Split(strings.TrimSuffix(drawn, "\n"), "\n")
	size := len([]rune(lines[0]))
	light := make([][]bool, 2*len(lines))
	for y, line := range lines {
		light[2*y], light[2*y+1] = make([]bool, size), make([]bool, size)
		for x, c := range []rune(line) {
			light[2*y][x] = c == '█' || c == '▀'
			light[2*y+1][x] = c == '█' || c == '▄'
		}
	}
	n := size - 2*quietZone
	m := make([][]bool, n)
	for y := range m {
		m[y] = make([]bool, n)
		for x := range m[y] {
			m[y][x] = !light[y+quietZone][x+quietZone]
		}
	}
	return m
}

// readQR decodes the QR code whose modules m are, dark true, as ISO/IEC
// 18004 reads one: the version from its size; the error correction level
// and mask from the format information, matched against all 32 of its
// BCH codewords; the data modules read in their two-column zigzag with the
// mask undone; the codewords dealt back into their blocks, each held to
// its Reed-Solomon check; then the byte-mode segment they carry. It knows
// the block structure of levels M and L, the levels QRText draws.
func readQR(m [][]bool) (string, error) {
	size := len(m)
	version := (size - 17) / 4
	if version < 1 || version > 40 || size != 4*version+17 {
		return "", fmt.Errorf("%d modules a side is no QR code's", size)
	}
	// The format information's first copy, bit i of 15 at its place
	// around the top-left finder.
	read := 0
	for i := 0; i < 15; i++ {
		var x, y int
		switch {
		case i < 6:
			x, y = 8, i
		case i == 6:
			x, y = 8, 7
		case i == 7:
			x, y = 8, 8
		case i == 8:
			x, y = 7, 8
		default:
			x, y = 14-i, 8
		}
		if m[y][x] {
			read |= 1 << i
		}
	}
	level, mask := -1, -1
	for data := 0; data < 32; data++ {
		rem := data
		for i := 0; i < 10; i++ {
			rem = rem<<1 ^ (rem>>9)*0x537
		}
		if (data<<10|rem)^0x5412 == read {
			level, mask = data>>3, data&7
		}
	}
	// The format information's level bits: M is 0, L is 1.
	if level != 0 && level != 1 {
		return "", fmt.Errorf("the format information %015b names no level M or L code", read)
	}

	function := make([][]bool, size)
	for y := range function {
		function[y] = make([]bool, size)
	}
	mark := func(x, y int) {
		if x >= 0 && y >= 0 && x < size && y < size {
			function[y][x] = true
		}
	}
	for i := 0; i < size; i++ {
		mark(6, i)
		mark(i, 6)
	}
	for _, c := range [][2]int{{3, 3}, {size - 4, 3}, {3, size - 4}} {
		for dy := -4; dy <= 4; dy++ {
			for dx := -4; dx <= 4; dx++ {
				mark(c[0]+dx, c[1]+dy)
			}
		}
	}
	align := alignmentCentres(version)
	for i, ay := range align {
		for j, ax := range align {
			if i == 0 && j == 0 || i == 0 && j == len(align)-1 || i == len(align)-1 && j == 0 {
				continue
			}
			for dy := -2; dy <= 2; dy++ {
				for dx := -2; dx <= 2; dx++ {
					mark(ax+dx, ay+dy)
				}
			}
		}
	}
	for i := 0; i < 9; i++ {
		mark(8, i)
		mark(i, 8)
	}
	for i := 0; i < 8; i++ {
		mark(size-1-i, 8)
		mark(8, size-1-i)
	}
	if version >= 7 {
		for i := 0; i < 18; i++ {
			a, b := size-11+i%3, i/3
			mark(a, b)
			mark(b, a)
		}
	}

	masks := []func(x, y int) bool{
		func(x, y int) bool { return (x+y)%2 == 0 },
		func(x, y int) bool { return y%2 == 0 },
		func(x, y int) bool { return x%3 == 0 },
		func(x, y int) bool { return (x+y)%3 == 0 },
		func(x, y int) bool { return (x/3+y/2)%2 == 0 },
		func(x, y int) bool { return x*y%2+x*y%3 == 0 },
		func(x, y int) bool { return (x*y%2+x*y%3)%2 == 0 },
		func(x, y int) bool { return ((x+y)%2+x*y%3)%2 == 0 },
	}
	raw := rawDataModules(version) / 8
	codewords := make([]byte, raw)
	bit := 0
	for right := size - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		upward := (right+1)&2 == 0
		for vert := 0; vert < size; vert++ {
			for j := 0; j < 2; j++ {
				x, y := right-j, vert
				if upward {
					y = size - 1 - vert
				}
				if function[y][x] || bit >= raw*8 {
					continue
				}
				if m[y][x] != masks[mask](x, y) {
					codewords[bit/8] |= 0x80 >> (bit % 8)
				}
				bit++
			}
		}
	}

	// Levels M's and L's blocks and error correction codewords per block,
	// by version (ISO/IEC 18004 table 9).
	blockCounts := [2][41]int{
		{0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49},
		{0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25},
	}
	eccCounts := [2][41]int{
		{0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28},
		{0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},
	}
	count, ecc := blockCounts[level][version], eccCounts[level][version]
	short, shortLen := count-raw%count, raw/count
	blocks := make([][]byte, count)
	for j := range blocks {
		blocks[j] = make([]byte, shortLen+1)
	}
	k := 0
	for i := 0; i <= shortLen; i++ {
		for j := range blocks {
			if i != shortLen-ecc || j >= short {
				blocks[j][i] = codewords[k]
				k++
			}
		}
	}
	var data []byte
	for j, b := range blocks {
		n := shortLen - ecc
		if j >= short {
			n++
		}
		word := append(slices.Clone(b[:n]), b[len(b)-ecc:]...)
		for i := 0; i < ecc; i++ {
			if s := syndrome(word, i); s != 0 {
				return "", fmt.Errorf("block %d fails its Reed-Solomon check (syndrome %d is %d)", j, i, s)
			}
		}
		data = append(data, b[:n]...)
	}

	pos := 0
	take := func(n int) int {
		v := 0
		for ; n > 0; n-- {
			v = v<<1 | int(data[pos/8]>>(7-pos%8)&1)
			pos++
		}
		return v
	}
	if mode := take(4); mode != 0b0100 {
		return "", fmt.Errorf("the data begins in mode %04b, not byte mode", mode)
	}
	length := take(8)
	if version > 9 {
		length = length<<8 | take(8)
	}
	if pos+8*length > 8*len(data) {
		return "", fmt.Errorf("the segment of %d bytes runs past the code's %d data codewords", length, len(data))
	}
	text := make([]byte, length)
	for i := range text {
		text[i] = byte(take(8))
	}
	if left := 8*len(data) - pos; left >= 4 && take(4) != 0 {
		return "", errors.New("a second segment follows the bytes")
	}
	return string(text), nil
}

// alignmentCentres are a version's alignment pattern centres along either
// axis.
func alignmentCentres(version int) []int {
	if version == 1 {
		return nil
	}
	n := version/7 + 2
	step := 26
	if version != 32 {
		step = (4*version + 2*n + 1) / (2*n - 2) * 2
	}
	out := make([]int, n)
	out[0] = 6
	for i, pos := n-1, 4*version+17-7; i >= 1; i, pos = i-1, pos-step {
		out[i] = pos
	}
	return out
}

// rawDataModules are the modules of a version that carry codewords and
// remainder bits: every module but the function patterns'.
func rawDataModules(version int) int {
	n := (16*version+128)*version + 64
	if version >= 2 {
		align := version/7 + 2
		n -= (25*align-10)*align - 55
		if version >= 7 {
			n -= 36
		}
	}
	return n
}

// syndrome is a Reed-Solomon codeword's value at α^i in GF(256) under the
// QR code's polynomial 0x11D, zero for each i below its error correction
// length when the codeword holds.
func syndrome(word []byte, i int) int {
	mul := func(a, b int) int {
		z := 0
		for bit := 7; bit >= 0; bit-- {
			z = z<<1 ^ (z>>7)*0x11d
			z ^= (b >> bit & 1) * a
		}
		return z
	}
	root := 1
	for ; i > 0; i-- {
		root = mul(root, 2)
	}
	s := 0
	for _, c := range word {
		s = mul(s, root) ^ int(c)
	}
	return s
}
