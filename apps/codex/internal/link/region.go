// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"tailscale.com/tailcfg"
)

// RegionFile is where the link service keeps the relay region it runs on,
// in the volume only it mounts (docker-compose.yml's link-state). The
// region is part of the link's address, so a start that chose another
// would change the link every installation holds: once a start has chosen
// one, every later start runs on it, whoever starts the service.
const RegionFile = "/var/lib/cyfr-link/region"

// RegionRefusal is a region file that does not read: the service does
// not start, and cyfr-link exits 2 with its sentence. It never chooses
// another region in its place.
type RegionRefusal struct{ error }

func (r RegionRefusal) Unwrap() error { return r.error }

// ReadRegion is the relay region kept at path: 0 when no file is there,
// and the number it holds, as writeRegion writes it, otherwise. Any
// other content, or a file that cannot be read, is a RegionRefusal naming
// the file and that removing it chooses a region anew. A snapshot's copy
// of the file is read by it too, when it is taken and before it is put
// back (cyfr backup, cyfr restore).
func ReadRegion(path string) (tailcfg.DERPRegionID, error) {
	b, err := os.ReadFile(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return 0, nil
	case err != nil:
		var pe *fs.PathError
		if errors.As(err, &pe) {
			err = pe.Err
		}
		return 0, RegionRefusal{fmt.Errorf("%s, where the link keeps its relay region, could not be read (%v); removing it chooses a region anew, which gives the link a new address to send every installation", path, err)}
	}
	text := strings.TrimSuffix(string(b), "\n")
	n, err := strconv.Atoi(text)
	if err != nil || n < 1 || strconv.Itoa(n) != text {
		return 0, RegionRefusal{fmt.Errorf("%s, where the link keeps its relay region, does not hold a region's number; removing it chooses a region anew, which gives the link a new address to send every installation", path)}
	}
	return tailcfg.DERPRegionID(n), nil
}

// writeRegion keeps region at path: a temporary file beside it, synced,
// renamed into place, and the folder synced, so a crash leaves no file or
// the whole one, never a part of it.
func writeRegion(path string, region tailcfg.DERPRegionID) (err error) {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".region-*")
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			os.Remove(f.Name())
		}
	}()
	if _, err := fmt.Fprintf(f, "%d\n", region); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
