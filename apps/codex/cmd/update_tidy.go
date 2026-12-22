// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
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
	"gopkg.in/yaml.v3"
)

// leftovers is what a finished update removed of what the updates before it
// kept (tidy), what it could not check or remove, the older copies in
// backups/ it leaves because it cannot prove they are its own, and whether
// an interrupt ended the removal.
type leftovers struct {
	copies, images, stay             int
	copyBytes, imageBytes, stayBytes uint64
	failed                           []string
	stopped                          bool
}

// tidy removes the copies the updates before this one took and the images
// only those copies named. It runs only once the new release runs, removes
// nothing it cannot prove is an earlier update's own, looks for an interrupt
// before each removal, and nothing it cannot remove fails the update.
func (u *updater) tidy() leftovers {
	var l leftovers
	u.tidyImages(&l, u.tidyCopies(&l))
	return l
}

// tidyCopies removes each copy in backups/ but this update's that is an
// earlier update's own (ownCopy), and answers the CYFR images those named. A
// person's copy (cyfr backup) and a folder with no record are none of its
// matter; every other folder with a record is counted.
func (u *updater) tidyCopies(l *leftovers) (named []string) {
	backups := filepath.Dir(u.snapshot)
	entries, err := os.ReadDir(backups)
	if err != nil {
		l.failed = append(l.failed, fmt.Sprintf("The copies in %s could not be read (%v), so they stay.", backups, err))
		return nil
	}
	for _, entry := range entries {
		dir := filepath.Join(backups, entry.Name())
		if !entry.IsDir() || dir == u.snapshot {
			continue
		}
		record, err := readRecord(dir)
		switch {
		case errors.Is(err, fs.ErrNotExist), err == nil && record.TakenBy == takenByBackup:
			continue
		case err != nil && !errors.As(err, new(notARecord)):
			l.failed = append(l.failed, fmt.Sprintf("The copy %s could not be checked (%v), so it stays.", dir, err))
			continue
		}
		paths, size, own := []string(nil), uint64(0), false
		if err == nil {
			paths, size, own = u.ownCopy(dir, record)
		}
		if !own {
			l.stay++
			l.stayBytes += folderBytes(dir)
			continue
		}
		images, unread := cyfrImages(filepath.Join(dir, ".env"), filepath.Join(dir, "compose"))
		if u.signalled() {
			l.stopped = true
			return named
		}
		if err := removeCopy(dir, record, paths); err != nil {
			l.failed = append(l.failed, fmt.Sprintf("The copy %s, which an earlier update took, could not be removed whole (%v). Remove what is left of it.", dir, err))
			continue
		}
		l.copies++
		l.copyBytes += size
		if unread != nil {
			l.failed = append(l.failed, fmt.Sprintf("The CYFR images the copy %s named could not be read (%v), so they stay.", dir, unread))
		}
		named = append(named, images...)
	}
	return named
}

// ownCopy is whether the copy at dir, by its record, is one an earlier update
// of this very CYFR took and nobody has touched since: it stands under the
// name that update gave it, was taken in this installation (installationOf),
// is one cyfr restore puts back, and holds what it held when the update
// finished it, and nothing more. paths are what it holds and size its files'.
func (u *updater) ownCopy(dir string, record snapshotManifest) (paths []string, size uint64, own bool) {
	if record.TakenBy != takenByUpdate || record.folderName() != filepath.Base(dir) ||
		record.Installation == "" || record.Installation != u.config.installation {
		return nil, 0, false
	}
	if _, err := readSnapshot(dir); err != nil {
		return nil, 0, false
	}
	paths, size, contents, err := contentsOf(dir)
	return paths, size, err == nil && contents == record.Contents
}

// removeCopy removes the copy at dir, which holds paths beside its record,
// each by its name, so a file put there since stays and its folder with it.
// The record says first that the copy is not complete, so one part removed is
// never restored, and goes last.
func removeCopy(dir string, record snapshotManifest, paths []string) error {
	record.Complete = false
	if err := writeRecord(dir, record); err != nil {
		return err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()
	for _, path := range slices.Backward(paths) {
		if err := root.Remove(path); err != nil {
			return err
		}
	}
	if err := root.Remove(recordFile); err != nil {
		return err
	}
	// Windows removes no folder that is open.
	root.Close()
	return os.Remove(dir)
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

// cyfrImages are the images under cyfrRepositories the services of the
// compose files name, whichever profile runs them, each reference read with
// what the .env file at env assigns (access.ComposeValue). It is an error
// where a reference cannot be told for certain: a file that takes services
// from another, or a variable .env does not assign.
func cyfrImages(env string, files ...string) ([]string, error) {
	assigned, err := os.ReadFile(env)
	if err != nil {
		return nil, err
	}
	var images []string
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		var compose struct {
			Include  any `yaml:"include"`
			Services map[string]struct {
				Image   string `yaml:"image"`
				Extends any    `yaml:"extends"`
			} `yaml:"services"`
		}
		if err := yaml.Unmarshal(data, &compose); err != nil {
			return nil, fmt.Errorf("%s does not read: %w", file, err)
		}
		if compose.Include != nil {
			return nil, fmt.Errorf("%s includes other files", file)
		}
		for name, service := range compose.Services {
			if from, ok := service.Extends.(map[string]any); ok && from["file"] != nil {
				return nil, fmt.Errorf("the service %s in %s extends one of another file", name, file)
			}
			ref, err := access.ComposeValue(assigned, service.Image)
			if err != nil {
				return nil, fmt.Errorf("the image of %s in %s: %w", name, file, err)
			}
			if tagged, _, _ := strings.Cut(ref, "@"); strings.HasSuffix(tagged, ":") || ref == "" && service.Image != "" {
				return nil, fmt.Errorf("the image of %s in %s has a blank in it", name, file)
			}
			repository, _, _ := splitImageReference(ref)
			if slices.Contains(cyfrRepositories, normalizeRepository(repository)) && !slices.Contains(images, ref) {
				images = append(images, ref)
			}
		}
	}
	return images, nil
}

// neededImages are the CYFR images the running stack names and those going
// back to this update's copy starts: its compose file and .env, beside the
// project's override file, and the old cyfr's image as Compose resolved it.
func (u *updater) neededImages() ([]string, error) {
	main, override, err := access.DefaultFiles(".")
	if err != nil {
		return nil, err
	}
	runs, back := []string{main}, []string{filepath.Join(u.snapshot, "compose")}
	if override != "" {
		runs, back = append(runs, override), append(back, override)
	}
	running, err := cyfrImages(".env", runs...)
	if err != nil {
		return nil, err
	}
	kept, err := cyfrImages(filepath.Join(u.snapshot, ".env"), back...)
	return slices.Concat(running, kept, []string{u.config.image}), err
}

// tidyImages removes the images named, which the copies the update has just
// removed named, but those still needed (neededImages). Each is removed by
// its id and never by force, so Docker keeps one a container uses, and one
// that has a name besides, of another repository or a tag no removed copy
// named, stays.
func (u *updater) tidyImages(l *leftovers, named []string) {
	if len(named) == 0 {
		return
	}
	if u.signalled() {
		l.stopped = true
		return
	}
	needed, err := u.neededImages()
	if err != nil {
		l.failed = append(l.failed, fmt.Sprintf("Which CYFR images are still needed could not be read (%v), so those of older releases stay.", err))
		return
	}
	ctx, cancel := u.detached(composeRunTimeout)
	defer cancel()
	listed, err := u.dockerOutput(ctx, "image", "ls", "--all", "--no-trunc", "--digests", "--format", "{{.ID}} {{.Repository}} {{.Tag}} {{.Digest}}")
	if err != nil {
		l.failed = append(l.failed, fmt.Sprintf("CYFR's images could not be listed (%v), so those of older releases stay.", err))
		return
	}
	var ids, stay []string
	for _, row := range strings.Split(listed, "\n") {
		field := strings.Fields(row)
		if len(field) != 4 {
			continue
		}
		id, tag := field[0], field[2]
		names := func(ref string) bool { return namesImage(ref, id, field[1], tag, field[3]) }
		told := func(ref string) bool {
			return sameRepository(ref, field[1]) && (tag == "<none>" || namesTag(ref, field[1], tag))
		}
		if slices.ContainsFunc(named, names) && !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
		if slices.ContainsFunc(needed, names) || !slices.ContainsFunc(named, told) {
			stay = append(stay, id)
		}
	}
	for _, id := range ids {
		if slices.Contains(stay, id) {
			continue
		}
		size, err := u.imageSize(id)
		if u.signalled() {
			l.stopped = true
			return
		}
		stays := false
		if err == nil {
			stays, err = u.removeOldImage(id)
		}
		switch {
		case err != nil:
			l.failed = append(l.failed, fmt.Sprintf("CYFR's image %s, of an older release, could not be removed (%v).", id, err))
		case !stays:
			l.images++
			l.imageBytes += size
		}
	}
}

// namesImage is whether ref names the image listed as id under repository,
// tag and digest: by its digest where ref has one, else by its tag.
func namesImage(ref, id, repository, tag, digest string) bool {
	_, _, refDigest := splitImageReference(ref)
	if refDigest == "" {
		return namesTag(ref, repository, tag)
	}
	return sameRepository(ref, repository) && (refDigest == digest || refDigest == id)
}

// namesTag is whether ref, its digest aside, is tag of repository.
func namesTag(ref, repository, tag string) bool {
	_, refTag, _ := splitImageReference(ref)
	return sameRepository(ref, repository) && cmp.Or(refTag, "latest") == tag
}

func sameRepository(ref, repository string) bool {
	repo, _, _ := splitImageReference(ref)
	return normalizeRepository(repo) == normalizeRepository(repository)
}

// imageSize is the size of the image id, layers other images share among it.
func (u *updater) imageSize(id string) (uint64, error) {
	ctx, cancel := u.detached(uninstallTimeout)
	defer cancel()
	said, err := u.dockerOutput(ctx, "image", "inspect", "--format", "{{.Size}}", id)
	if err != nil {
		return 0, err
	}
	return strconv.ParseUint(strings.TrimSpace(said), 10, 64)
}

// removeOldImage removes the image id, or answers that Docker keeps it
// (removeImage).
func (u *updater) removeOldImage(id string) (stays bool, err error) {
	ctx, cancel := u.detached(uninstallTimeout)
	defer cancel()
	return removeImage(ctx, u.engine.Docker(), id)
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
// because it cannot prove they are its own, "" for none.
func (l leftovers) left(backups string) string {
	switch l.stay {
	case 0:
		return ""
	case 1:
		return fmt.Sprintf("%s holds an older copy (%s) that may be yours or another CYFR's, so it stays. Remove it if you do not need it.", backups, sizeWords(l.stayBytes))
	}
	return fmt.Sprintf("%s holds %d older copies (%s) that may be yours or another CYFR's, so they stay. Remove the ones you do not need.", backups, l.stay, sizeWords(l.stayBytes))
}
