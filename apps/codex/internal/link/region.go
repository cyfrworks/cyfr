// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/logger"
)

// RegionFile is where the link service keeps the relay region it runs on,
// in the volume only it mounts (docker-compose.yml's link-state). The
// region is part of the link's address, so a start that chose another
// would change the link every installation holds: once a start has chosen
// one, every later start runs on it, whoever starts the service.
const RegionFile = "/var/lib/cyfr-link/region"

// RegionWord is the word by which cyfr-link says the region it keeps, and
// RegionMarker begins the line it says it on.
const (
	RegionWord   = "region"
	RegionMarker = "CYFR_LINK_REGION="
)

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

// writeRegion keeps region at path.
func writeRegion(path string, region tailcfg.DERPRegionID) error {
	return writeWhole(path, fmt.Appendf(nil, "%d\n", region))
}

// KeptRegion is the relay region of Tailscale's that a start of the service runs
// on where it keeps one at path (Start), by the map such a start takes; nil where
// none is kept, which the next start on Tailscale's relays chooses.
func KeptRegion(ctx context.Context, path string, logf logger.Logf) (*tailcfg.DERPRegion, error) {
	return keptRegion(ctx, path, tailcat.DefaultDERPMapURL, logf)
}

func keptRegion(ctx context.Context, path, mapURL string, logf logger.Logf) (*tailcfg.DERPRegion, error) {
	kept, err := ReadRegion(path)
	if err != nil || kept == 0 {
		return nil, err
	}
	relays, err := keptRelayMap(path, logf).now(ctx, mapURL)
	if err != nil {
		return nil, err
	}
	return regionOf(ctx, tailcat.ConnInfo{RegionID: kept}, relays)
}

// regionOf is the relay region that ci names, by relays: one that has a relay.
func regionOf(ctx context.Context, ci tailcat.ConnInfo, relays *tailcfg.DERPMap) (*tailcfg.DERPRegion, error) {
	if err := ci.Expand(ctx, tailcat.ExpandForServer, relays); err != nil {
		return nil, fmt.Errorf("choose the relay region: %w", err)
	}
	if !carries(ci.Region[0]) {
		return nil, errors.New("choose the relay region: it has no relay")
	}
	return ci.Region[0], nil
}

// relayMap is the map of Tailscale's relays as a start was last given it, kept
// beside the region's file. What is kept is a map with a relay in it, whatever
// regions it holds, and stays until another such one is given.
type relayMap struct {
	path string // empty keeps none
	logf logger.Logf
}

func keptRelayMap(regionFile string, logf logger.Logf) *relayMap {
	m := &relayMap{logf: logf}
	if regionFile != "" {
		m.path = filepath.Join(filepath.Dir(regionFile), "relays.json")
	}
	return m
}

// now is the map to run by: the one that is given at url, which is kept then,
// or the one kept, of whatever age, where none is given. An answer that names
// no relay, as one that says the site is down, gives none. One that cannot be
// kept stops nothing, and is said.
func (m *relayMap) now(ctx context.Context, url string) (*tailcfg.DERPMap, error) {
	given, why := tailcat.FetchDERPMap(ctx, tailcat.ExpandForServer, tailcat.DERPMapURL(url), asksAnew{})
	if why == nil && !namesRelay(given) {
		why = fmt.Errorf("%s names no relay", url)
	}
	if why == nil {
		content, err := json.Marshal(given)
		if err == nil && m.path != "" {
			err = writeWhole(m.path, content)
		}
		if err != nil {
			m.logf("the map of the relays could not be kept in %s: %v", m.path, err)
		}
		return given, nil
	}
	kept, at, err := m.kept()
	if err != nil {
		return nil, fmt.Errorf("fetch the map of the relays: %w", why)
	}
	m.logf("the map of the relays could not be fetched (%v): it was last given %s ago, so the service runs by the one kept in %s", why, aged(time.Since(at)), m.path)
	return kept, nil
}

// kept is the map that is kept, and when it was given.
func (m *relayMap) kept() (*tailcfg.DERPMap, time.Time, error) {
	content, err := os.ReadFile(m.path)
	if err != nil {
		return nil, time.Time{}, err
	}
	is, err := os.Stat(m.path)
	if err != nil {
		return nil, time.Time{}, err
	}
	var kept tailcfg.DERPMap
	if err := json.Unmarshal(content, &kept); err != nil {
		return nil, time.Time{}, err
	}
	return &kept, is.ModTime(), nil
}

// namesRelay is whether m has a relay that carries traffic.
func namesRelay(m *tailcfg.DERPMap) bool {
	for _, region := range m.Regions {
		if carries(region) {
			return true
		}
	}
	return false
}

// carries is whether region, or none, has a relay that carries traffic.
func carries(region *tailcfg.DERPRegion) bool {
	return region != nil && slices.ContainsFunc(region.Nodes, func(node *tailcfg.DERPNode) bool {
		return node != nil && node.HostName != "" && !node.STUNOnly
	})
}

// aged is how long something took, as a log says it: in hours, and in days from
// two of them on.
func aged(age time.Duration) string {
	hours := max(0, int(age.Hours()))
	switch {
	case hours < 2:
		return "less than two hours"
	case hours < 48:
		return fmt.Sprintf("%d hours", hours)
	default:
		return fmt.Sprintf("%d days", hours/24)
	}
}

// asksAnew has tailcat ask for the map at every start: what is kept of it is
// relayMap's.
type asksAnew struct{}

func (asksAnew) Get(string) (data []byte, etag string, storedAt time.Time, ok bool) { return }
func (asksAnew) Put(string, []byte, string) error                                   { return nil }

// writeWhole keeps content at path: a temporary file beside it, synced,
// renamed into place, and the folder synced, so a crash leaves what was there
// or the whole of content, never a part of it.
func writeWhole(path string, content []byte) (err error) {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, "."+filepath.Base(path)+"-*")
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			os.Remove(f.Name())
		}
	}()
	if _, err := f.Write(content); err != nil {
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
