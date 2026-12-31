// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Command links prints the brain drivers' programs as the image holds them
// (Dockerfile.locus), one a line: a driver's word, and after a space the
// program it is a link to when it is built as another's.
package main

import (
	"fmt"

	"github.com/cyfr/locus/keeper/internal/drivers"
)

func main() {
	for _, d := range drivers.All() {
		if d.Driver == d.Binary {
			fmt.Println(d.Driver)
			continue
		}
		fmt.Println(d.Driver, d.Binary)
	}
}
