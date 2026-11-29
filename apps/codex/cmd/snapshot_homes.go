// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

// The folders programs keep (a person's disk on the Locus service's
// kept-homes mount: a folder, or a sparse image where the machine gives
// each person a VM, beside the keeper's records and packs) are a part of
// every snapshot of a configuration whose Locus service mounts them,
// homes: one POSIX tar that GNU tar writes in a run through the stack,
// stored as it comes. It keeps every file's bytes, its owner and group as
// numbers, its mode, links and times, and an image's holes as holes; it
// does not keep a folder's extended attributes or ACLs, nor a socket. A
// restore empties the mount and extracts the part back into it, in a run
// that mounts that mount alone, writable, and holds no capability but
// keptWriteCapabilities, so nothing the archive holds lands anywhere else.

// keptRoot is where the Locus image's keeper keeps the folders programs
// keep (Dockerfile.locus, --kept-homes), and where a run through the
// stack mounts them.
const keptRoot = "/var/lib/locus/kept"

// keptWriteCapabilities are what a restore's write of the folders programs
// keep holds, each shown needed by run: CHOWN gives each entry its owner
// and group; DAC_OVERRIDE lets the clear enter and empty a folder only its
// person's uid may; FOWNER lets tar set the mode of an entry it has given
// to another uid, without which it fails; FSETID keeps a set-group-id bit
// on an entry whose group the container's root is not in, which the
// kernel otherwise drops without a word.
var keptWriteCapabilities = []string{"CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID"}

// keptHomes is the Locus service's kept-homes mount as docker mounts it,
// and, for a named volume, its name in the compose file.
type keptHomes struct {
	mount  composeMount
	volume string
}

// keptIn answers the kept-homes mount of the configuration's Locus
// service, the one whose image is the Locus image's repository, or nil
// when the configuration runs no Locus service; problem says why a mount
// there is one no snapshot can hold.
func keptIn(config composeConfig) (kept *keptHomes, problem string) {
	names := make([]string, 0, len(config.Services))
	for name := range config.Services {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		svc := config.Services[name]
		if repository, _, _ := splitImageReference(svc.Image); normalizeRepository(repository) != release.RepoCyfrLocus {
			continue
		}
		mounts, err := svc.mounts()
		if err != nil {
			return nil, err.Error()
		}
		i := slices.IndexFunc(mounts, func(m composeMount) bool { return path.Clean(m.Target) == keptRoot })
		if i < 0 {
			return nil, fmt.Sprintf("the Locus service %s mounts nothing at %s, where the folders programs keep lie", name, keptRoot)
		}
		declared := mounts[i]
		resolved := config.resolve([]composeMount{declared})
		if (declared.Type != "volume" && declared.Type != "bind") || len(resolved) != 1 || resolved[0].Type == "tmpfs" {
			return nil, fmt.Sprintf("the Locus service %s keeps the folders programs keep on a %s mount at %s, which no snapshot can hold", name, cmpString(declared.Type, "nameless"), keptRoot)
		}
		kept = &keptHomes{mount: resolved[0]}
		if declared.Type == "volume" {
			kept.volume = declared.Source
		}
		return kept, ""
	}
	return nil, ""
}

// readHomes writes the folders programs keep into the new snapshot
// directory dir as its part homes, read through the stack.
func (u *updater) readHomes(dir string) error {
	fmt.Fprintln(u.out, "Reading the folders programs keep...")
	return u.runStack(context.WithoutCancel(u.ctx), stackCall{kept: true, consume: func(r io.Reader) error {
		return copyTo(r, dir+string(os.PathSeparator)+"homes")
	}}, "tar", "--sparse", "--numeric-owner", "--format=posix", "-C", keptRoot, "-cf", "-", ".")
}

// writeHomes puts the snapshot's folders programs keep back: the
// kept-homes volume made where it is not there yet, as compose would make
// it, then everything on the mount removed and the part extracted onto
// it, both through the stack. Each is whole or fails, so a restore run
// again after a failure puts the part back from the start.
func (r *restorer) writeHomes() error {
	k := r.config.kept
	// Opened first, so a part that does not open empties nothing.
	f, err := os.Open(r.snap.path("homes"))
	if err != nil {
		return err
	}
	if k.mount.Type == "volume" {
		ctx, cancel := r.detached(composeRunTimeout)
		_, err := r.dockerOutput(ctx, nil, "volume", "inspect", "--format", "{{.Name}}", k.mount.Source)
		cancel()
		if err != nil {
			ctx, cancel := r.detached(composeRunTimeout)
			_, err = r.dockerOutput(ctx, nil, "volume", "create",
				"--label", "com.docker.compose.project="+access.ProjectName("."),
				"--label", "com.docker.compose.volume="+k.volume, k.mount.Source)
			cancel()
			if err != nil {
				f.Close()
				return fmt.Errorf("docker could not make the volume %s, which holds the folders programs keep (%v)", k.mount.Source, err)
			}
		}
	}
	free := context.WithoutCancel(r.ctx)
	writable := []string{keptRoot}
	if err := r.runStack(free, stackCall{kept: true, writable: writable}, "find", keptRoot, "-mindepth", "1", "-delete"); err != nil {
		f.Close()
		return err
	}
	return r.runStack(free, stackCall{kept: true, writable: writable, stdin: f},
		"tar", "-x", "-f", "-", "-C", keptRoot, "--numeric-owner", "--same-owner", "--same-permissions")
}

// checkRoom refuses, before anything stops, a snapshot the disk that holds
// backups/ has not the room for: the folders programs keep, the storage
// root and the SQLite database, each as many bytes as it takes on its own
// disk (du), and a twentieth more for the archives' own records. A
// PostgreSQL dump is not counted: its size is known only once it is made.
func (u *updater) checkRoom() error {
	c := u.config
	type need struct {
		what  string
		bytes uint64
	}
	var needs []need
	measure := func(what string, kept bool, paths ...string) error {
		bytes, err := u.duThroughStack(kept, paths...)
		if err != nil {
			return fmt.Errorf("cyfr %s could not measure %s through the stack (%v); nothing was changed", u.command, what, err)
		}
		needs = append(needs, need{what, bytes})
		return nil
	}
	if c.kept != nil {
		if err := measure("the folders programs keep", true, keptRoot); err != nil {
			return err
		}
	}
	if c.storage == "local" {
		if err := measure("the storage root", false, c.dataPath); err != nil {
			return err
		}
	}
	if c.adapter == "sqlite" && (c.storage != "local" || !underPath(c.dbReal, c.dataPath)) {
		if err := measure("the database", false, c.dbReal); err != nil {
			return err
		}
	}
	var total uint64
	for _, n := range needs {
		total += n.bytes
	}
	total += total / 20
	where := "backups"
	if _, err := os.Stat(where); errors.Is(err, fs.ErrNotExist) {
		where = "."
	}
	free, err := freeBytes(where)
	if err != nil {
		return fmt.Errorf("cyfr %s could not read how much room the disk that holds backups/ has (%v); nothing was changed", u.command, err)
	}
	if total <= free {
		return nil
	}
	var parts []string
	for _, n := range needs {
		parts = append(parts, n.what+" "+sizeWords(n.bytes))
	}
	return fmt.Errorf("The snapshot needs about %s in backups/ (%s), and the disk that holds backups/ has %s free; nothing was stopped or changed. Free at least %s there and run 'cyfr %s' again",
		sizeWords(total), strings.Join(parts, ", "), sizeWords(free), sizeWords(total-free), u.command)
}

// duThroughStack answers how many bytes the container paths take on
// their disks, each entry counted once (du -s -c), read through the stack:
// the folders programs keep with kept, the cyfr service's mounts without.
func (u *updater) duThroughStack(kept bool, paths ...string) (uint64, error) {
	var last string
	err := u.runStack(u.ctx, stackCall{kept: kept, consume: func(r io.Reader) error {
		lines := bufio.NewScanner(io.LimitReader(r, 1<<20))
		for lines.Scan() {
			last = lines.Text()
		}
		return lines.Err()
	}}, "du", append([]string{"-s", "-c", "-B1", "--"}, paths...)...)
	if err != nil {
		return 0, err
	}
	field, _, _ := strings.Cut(last, "\t")
	bytes, err := strconv.ParseUint(field, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("du answered %q", last)
	}
	return bytes, nil
}

// sizeWords is n bytes for reading: GiB with one decimal from 1 GiB on,
// else whole MiB, rounded up.
func sizeWords(n uint64) string {
	if n >= 1<<30 {
		return strconv.FormatFloat(float64(n)/(1<<30), 'f', 1, 64) + " GiB"
	}
	return strconv.FormatUint((n+(1<<20)-1)>>20, 10) + " MiB"
}
