// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package setup holds the QR code the device's pages draw a recovery code
// or an add-device address with (QRSVG, internal/shell) and, in
// assets/logo.png, the CYFR app's icon (apps/codex/desktop/scripts/
// build.mjs), made from Prism's logo (TestLogoIsTheShippedLogoScaled),
// which the app's Connect page shows too (Logo).
package setup

import (
	_ "embed"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/boombuler/barcode/qr"
)

// Logo is assets/logo.png, CYFR's logo as the app's icon has it, which
// the app's Connect page shows (internal/desktop).
//
//go:embed assets/logo.png
var Logo []byte

// quietZone is the light border around a QR code, in modules, that a
// reader needs to find it.
const quietZone = 4

// QRSVG is text as a QR code (error correction M), drawn as an SVG image
// of one dark path on a light square, one unit per module (QRPath). The
// image carries no text of its own.
func QRSVG(text string) (string, error) {
	size, path, err := QRPath(text)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges"><rect width="%d" height="%d" fill="#fff"/><path fill="#000" d="%s"/></svg>`, size, size, size, size, path), nil
}

// QRPath is text as a QR code (error correction M): the side of its
// square in modules, quiet zone included, and its dark modules as one SVG
// path, one unit a module, which a page with no markup of the server's
// draws itself.
func QRPath(text string) (int, string, error) {
	m, err := qrModules(text)
	if err != nil {
		return 0, "", err
	}
	var path strings.Builder
	for y, row := range m {
		for x, dark := range row {
			if dark {
				fmt.Fprintf(&path, "M%d %dh1v1h-1z", x+quietZone, y+quietZone)
			}
		}
	}
	return len(m) + 2*quietZone, path.String(), nil
}

// terminalColumns is the narrowest terminal a code QRText draws is meant
// to fit.
const terminalColumns = 80

// qrModules is text's QR code at error correction M as its modules, rows
// top to bottom, true for a dark module.
func qrModules(text string) ([][]bool, error) { return qrModulesAt(text, qr.M) }

// qrModulesAt is qrModules at the error correction level.
func qrModulesAt(text string, level qr.ErrorCorrectionLevel) ([][]bool, error) {
	code, err := qr.Encode(text, level, qr.Auto)
	if err != nil {
		return nil, fmt.Errorf("the text does not fit a QR code: %w", err)
	}
	b := code.Bounds()
	m := make([][]bool, b.Dy())
	for y := range m {
		m[y] = make([]bool, b.Dx())
		for x := range m[y] {
			r, g, bl, _ := code.At(b.Min.X+x, b.Min.Y+y).RGBA()
			m[y][x] = r+g+bl < 3*0x8000
		}
	}
	return m, nil
}

// QRText is text as a QR code drawn in a terminal, two modules a
// character cell high with half blocks, quiet zone included. The light
// modules are drawn, since a terminal's text is light on a dark ground
// more often than not; a phone's camera reads the code either way round.
// A Linux console (TERM=linux) gets none: the fonts console-setup gives it
// hold no half blocks (Ubuntu 26.04's Lat15, Uni2 and Uni3 lack U+2580 and
// U+2584), so the code would draw as a jumble, and the text alone is shown.
// Its error correction is M, or L where M's code with its quiet zone is
// wider than terminalColumns and L's is not: the setup link, about 340
// bytes, is a version 14 code at M, 81 columns, and a version 12 at L, 73.
func QRText(text string) (string, error) {
	if os.Getenv("TERM") == "linux" {
		return "", errors.New("a Linux console's font draws no half blocks")
	}
	m, err := qrModules(text)
	if err != nil {
		return "", err
	}
	if len(m)+2*quietZone > terminalColumns {
		if l, err := qrModulesAt(text, qr.L); err == nil && len(l)+2*quietZone <= terminalColumns {
			m = l
		}
	}
	size := len(m) + 2*quietZone
	light := func(x, y int) bool {
		x, y = x-quietZone, y-quietZone
		return y < 0 || y >= len(m) || x < 0 || x >= len(m) || !m[y][x]
	}
	var b strings.Builder
	for y := 0; y < size; y += 2 {
		for x := 0; x < size; x++ {
			top, bottom := light(x, y), y+1 < size && light(x, y+1)
			switch {
			case top && bottom:
				b.WriteString("█")
			case top:
				b.WriteString("▀")
			case bottom:
				b.WriteString("▄")
			default:
				b.WriteString(" ")
			}
		}
		b.WriteByte('\n')
	}
	return b.String(), nil
}
