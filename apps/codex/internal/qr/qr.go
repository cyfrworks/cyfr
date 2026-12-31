// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package qr draws text as a QR code in a terminal: a link or an address a
// person's phone opens.
package qr

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/boombuler/barcode/qr"
)

// quietZone is the light border around a QR code, in modules, that a
// reader needs to find it.
const quietZone = 4

// terminalColumns is the narrowest terminal a code Text draws is meant
// to fit.
const terminalColumns = 80

// modules is text's QR code at error correction M as its modules, rows
// top to bottom, true for a dark module.
func modules(text string) ([][]bool, error) { return modulesAt(text, qr.M) }

// modulesAt is modules at the error correction level.
func modulesAt(text string, level qr.ErrorCorrectionLevel) ([][]bool, error) {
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

// Text is text as a QR code drawn in a terminal, two modules a
// character cell high with half blocks, quiet zone included. The light
// modules are drawn, since a terminal's text is light on a dark ground
// more often than not; a phone's camera reads the code either way round.
// A Linux console (TERM=linux) gets none: the fonts console-setup gives it
// hold no half blocks (Ubuntu 26.04's Lat15, Uni2 and Uni3 lack U+2580 and
// U+2584), so the code would draw as a jumble, and the text alone is shown.
// Its error correction is M, or L where M's code with its quiet zone is
// wider than terminalColumns and L's is not: the setup link, about 340
// bytes, is a version 14 code at M, 81 columns, and a version 12 at L, 73.
func Text(text string) (string, error) {
	if os.Getenv("TERM") == "linux" {
		return "", errors.New("a Linux console's font draws no half blocks")
	}
	m, err := modules(text)
	if err != nil {
		return "", err
	}
	if len(m)+2*quietZone > terminalColumns {
		if l, err := modulesAt(text, qr.L); err == nil && len(l)+2*quietZone <= terminalColumns {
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
