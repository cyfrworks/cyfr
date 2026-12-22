// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

// leftovers is what a finished update removed of what the updates before it
// kept (tidy), what of that it could not remove, and the older copies in
// backups/ it leaves because they may be a person's.
type leftovers struct {
	copies, images, stay             int
	copyBytes, imageBytes, stayBytes uint64
	failed                           []string
}

// tidy removes what the updates before this one kept: their copies and
// CYFR's images of releases neither the running stack nor this update's own
// copy names. It runs only once the new release runs, and nothing it cannot
// remove fails the update.
func (u *updater) tidy() leftovers {
	var l leftovers
	u.tidyCopies(&l)
	u.tidyImages(&l)
	return l
}

// tidyCopies removes each copy in backups/ whose own record says an update
// took it (snapshotManifest.TakenBy) and that stands under the name that
// update gave it, but this update's. One somebody renamed or duplicated is
// theirs, whatever its record says: it stays, as do a copy a person took, one
// whose record does not say who took it and everything that holds no copy's
// record.
func (u *updater) tidyCopies(l *leftovers) {
	backups := filepath.Dir(u.snapshot)
	entries, err := os.ReadDir(backups)
	if err != nil {
		l.failed = append(l.failed, fmt.Sprintf("The copies in %s could not be read (%v), so they stay.", backups, err))
		return
	}
	for _, entry := range entries {
		dir := filepath.Join(backups, entry.Name())
		if !entry.IsDir() || dir == u.snapshot {
			continue
		}
		record, err := readRecord(dir)
		if err != nil {
			continue
		}
		switch {
		case record.TakenBy == takenByUpdate && record.folderName() == entry.Name():
			size := folderBytes(dir)
			if err := removeCopy(dir, record); err != nil {
				l.failed = append(l.failed, fmt.Sprintf("The copy %s, which an earlier update took, could not be removed (%v).", dir, err))
				continue
			}
			l.copies++
			l.copyBytes += size
		case record.TakenBy == takenByUpdate, record.TakenBy == "":
			l.stay++
			l.stayBytes += folderBytes(dir)
		}
	}
}

// removeCopy removes the copy at dir. Its record says first that it is not
// complete, so a copy part removed is never restored, and goes last, so the
// next update still knows whose it is.
func removeCopy(dir string, record snapshotManifest) error {
	record.Complete = false
	if err := writeRecord(dir, record); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.Name() == recordFile {
			continue
		}
		if err := os.RemoveAll(filepath.Join(dir, entry.Name())); err != nil {
			return err
		}
	}
	return os.RemoveAll(dir)
}

// folderBytes is the size of the files under dir, those that read.
func folderBytes(dir string) uint64 {
	var total uint64
	_ = filepath.WalkDir(dir, func(_ string, d fs.DirEntry, err error) error {
		if err != nil || !d.Type().IsRegular() {
			return nil
		}
		if info, err := d.Info(); err == nil {
			total += uint64(info.Size())
		}
		return nil
	})
	return total
}

// cyfrRepositories are the repositories CYFR's own images are published
// under. Caddy's and Tailscale's, which the stack runs too, are theirs.
var cyfrRepositories = []string{release.RepoCyfr, release.RepoCyfrEnterprise, release.RepoCyfrLocus}

// tidyImages removes the images on this machine under cyfrRepositories, but
// those the release's docker-compose.yml names and those the compose file in
// this update's copy named, which going back starts. Each is removed by its
// id and never by force, so Docker keeps one a container uses or another
// name holds.
func (u *updater) tidyImages(l *leftovers) {
	ctx, cancel := u.detached(composeRunTimeout)
	defer cancel()
	listed, err := u.dockerOutput(ctx, "image", "ls", "--no-trunc", "--digests", "--format", "{{.ID}} {{.Repository}} {{.Tag}} {{.Digest}}")
	if err != nil {
		l.failed = append(l.failed, fmt.Sprintf("CYFR's images could not be listed (%v), so those of older releases stay.", err))
		return
	}
	// The old cyfr's image is there as Compose resolved it too, where the
	// compose file names it by a variable.
	needed := append(slices.Clone(u.compose.pulls), u.config.image)
	for _, line := range u.compose.managed {
		needed = append(needed, line.value)
	}
	var ids, kept []string
	for _, row := range strings.Split(listed, "\n") {
		field := strings.Fields(row)
		if len(field) != 4 || !slices.Contains(cyfrRepositories, normalizeRepository(field[1])) {
			continue
		}
		id := field[0]
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
		if slices.ContainsFunc(needed, func(ref string) bool { return namesImage(ref, id, field[1], field[2], field[3]) }) {
			kept = append(kept, id)
		}
	}
	for _, id := range ids {
		if slices.Contains(kept, id) {
			continue
		}
		size, stays, err := u.removeOldImage(id)
		switch {
		case err != nil:
			l.failed = append(l.failed, fmt.Sprintf("CYFR's image %s, of another release, could not be removed (%v).", id, err))
		case !stays:
			l.images++
			l.imageBytes += size
		}
	}
}

// namesImage is whether ref names the image listed as id under repository,
// tag and digest: by its digest where ref has one, else by its tag.
func namesImage(ref, id, repository, tag, digest string) bool {
	repo, refTag, refDigest := splitImageReference(ref)
	if normalizeRepository(repo) != normalizeRepository(repository) {
		return false
	}
	if refDigest != "" {
		return refDigest == digest || refDigest == id
	}
	if refTag == "" {
		refTag = "latest"
	}
	return refTag == tag
}

// removeOldImage removes the image id and answers its size, layers other
// images share among it, or that Docker keeps it (removeImage).
func (u *updater) removeOldImage(id string) (size uint64, stays bool, err error) {
	ctx, cancel := u.detached(uninstallTimeout)
	defer cancel()
	said, err := u.dockerOutput(ctx, "image", "inspect", "--format", "{{.Size}}", id)
	if err != nil {
		return 0, false, err
	}
	if size, err = strconv.ParseUint(strings.TrimSpace(said), 10, 64); err != nil {
		return 0, false, err
	}
	stays, err = removeImage(ctx, u.engine.Docker(), id)
	return size, stays, err
}

// removeImage removes image, never by force, and answers whether Docker
// keeps it because a container uses it or another name holds it. An image
// that is not there is removed already.
func removeImage(ctx context.Context, docker access.Docker, image string) (stays bool, err error) {
	res, err := docker.Run(ctx, access.Call{Args: []string{"image", "rm", image}, Deadline: callDeadline(ctx)})
	stderr := strings.TrimSpace(string(res.Stderr))
	switch {
	case res.ExitCode == 0:
		return false, err
	case strings.Contains(stderr, "No such image"):
		return false, nil
	case strings.Contains(stderr, "conflict"), strings.Contains(stderr, "is being used by"):
		return true, nil
	case stderr == "":
		return false, err
	}
	return false, errors.New("docker image rm exited " + strconv.Itoa(res.ExitCode) + ": " + stderr)
}

// removed says what the update removed and how much room that gave back, ""
// for nothing. Images share layers, so theirs is the most it can be.
func (l leftovers) removed() string {
	var parts []string
	switch {
	case l.copies == 1:
		parts = append(parts, fmt.Sprintf("the copy an earlier update took (%s)", sizeWords(l.copyBytes)))
	case l.copies > 1:
		parts = append(parts, fmt.Sprintf("the %d copies earlier updates took (%s)", l.copies, sizeWords(l.copyBytes)))
	}
	switch {
	case l.images == 1:
		parts = append(parts, fmt.Sprintf("a CYFR image no longer needed (up to %s)", sizeWords(l.imageBytes)))
	case l.images > 1:
		parts = append(parts, fmt.Sprintf("%d CYFR images no longer needed (up to %s)", l.images, sizeWords(l.imageBytes)))
	}
	if len(parts) == 0 {
		return ""
	}
	return "Removed " + strings.Join(parts, " and ") + "."
}

// left says which older copies in the folder backups the update leaves
// because they may be a person's, "" for none.
func (l leftovers) left(backups string) string {
	switch l.stay {
	case 0:
		return ""
	case 1:
		return fmt.Sprintf("%s holds an older copy (%s) that may be yours, so it stays. Remove it if you do not need it.", backups, sizeWords(l.stayBytes))
	}
	return fmt.Sprintf("%s holds %d older copies (%s) that may be yours, so they stay. Remove the ones you do not need.", backups, l.stay, sizeWords(l.stayBytes))
}
