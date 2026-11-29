// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

// ReadRegion reads a copy of the region file at path as the link service
// reads its own (readRegion): the number it holds, or a RegionRefusal for
// one the service would not start on. A snapshot's copy is checked by it,
// when it is taken and before it is put back.
func ReadRegion(path string) (int, error) {
	region, err := readRegion(path)
	return int(region), err
}
