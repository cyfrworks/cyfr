// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// A snapshot reads CYFR's storage (the SQLite database with its
// write-ahead log, and the local storage root) through the stack itself,
// as the server sees it: one-off containers of the image the cyfr service
// runs, each mount of the service's resolved configuration mounted read
// only where the service mounts it, run as the container's root holding no
// capability but reading past permissions (DAC_READ_SEARCH). They run only
// programs that read (realpath, find and tar) and write nothing: their root
// filesystem and every mount are read only, which also keeps a read from
// changing an access time, they never pull, have no network and log
// nothing, and the image's entrypoint (which hands /app/data to the image's
// user) is skipped. tar streams to cyfr's standard output, and cyfr, run as
// the person, writes every file of the snapshot itself, so the snapshot is
// the person's whatever owns the storage. It is the one way the snapshot
// reads the storage, on every platform.
//
// What the snapshot holds is what the host copy before it held: the
// database the service opens, its links resolved, and the write-ahead log
// beside that file; the storage root as the service sees it, links kept as
// links, without the database's files or the access engine's state, which
// are left out by which file they are (device and inode), however a mount
// spells their path. A hosting machine has no database of its own: each
// of its CYFRs' databases, with whatever -wal and -shm lie beside it,
// its storage and its secrets lie in its folder under the storage root
// (cyfrs/<id>/), which the storage holds whole, or on S3 storage the
// part cyfrsPart.

// Each read through the stack ends when it has streamed nothing for
// stackReadStall, and in any case at stackReadBackstop, the bound the
// engine's watchdog holds a call to after cyfr itself is gone; a large
// healthy copy keeps making progress and is never cut off by its size.
var (
	stackReadStall    = 10 * time.Minute
	stackReadBackstop = 24 * time.Hour
)

// stackEntry is one entry of a listing through the stack: the container
// path, its type as find writes it (f, d, l, ...), its size and its
// identity, device and inode.
type stackEntry struct {
	path string
	kind byte
	size int64
	id   string
}

// stackRunArgs are the docker arguments of a run through the stack named
// name that runs program with args as call says, stdin open when the
// program reads its standard input. A read (call.writable nil) mounts
// every mount of the service read only and holds no capability but
// reading past permissions; a write mounts the mounts at the container
// paths call.writable writable, every other read only, and holds no
// capability but writing past permissions, and is labelled the project's
// (restoreWriteLabel), so a later restore of the project removes one an
// earlier one left (removeLeftWrites); call.capabilities, when set, are
// what it holds instead. A run of the folders programs keep (call.kept)
// mounts the Locus service's kept-homes mount alone, at keptRoot, and one
// given mounts of its own (call.mounts) those alone. Each of
// call.env is set in the run's environment.
func stackRunArgs(name string, c *stackConfig, call stackCall, program string, args ...string) []string {
	writable := call.writable
	capabilities := []string{"DAC_READ_SEARCH"}
	switch {
	case call.capabilities != nil:
		capabilities = call.capabilities
	case writable != nil:
		capabilities = []string{"DAC_OVERRIDE"}
	}
	run := access.ContainerRun("--rm", "--name", name)
	if writable != nil {
		run = append(run, "--label", restoreWriteLabel+"="+access.ProjectName("."))
	}
	run = append(run, "--pull", "never", "--network", "none", "--log-driver", "none",
		"--user", "0:0", "--cap-drop", "ALL")
	for _, capability := range capabilities {
		run = append(run, "--cap-add", capability)
	}
	run = append(run, "--security-opt", "no-new-privileges", "--read-only")
	for _, setting := range call.env {
		run = append(run, "-e", setting)
	}
	if call.stdin != nil {
		run = append(run, "-i")
	}
	run = append(run, "--entrypoint", program)
	mounts := c.mounts
	switch {
	case call.mounts != nil:
		mounts = call.mounts
	case call.kept:
		mounts = []composeMount{c.kept.mount}
	}
	for _, m := range mounts {
		run = append(run, "--mount", mountSpec(m, !slices.Contains(writable, path.Clean(m.Target))))
	}
	return append(append(run, c.image), args...)
}

// mountSpec is the service's mount m as docker's --mount, read only when
// readonly.
func mountSpec(m composeMount, readonly bool) string {
	fields := []string{"type=" + m.Type}
	if m.Source != "" {
		fields = append(fields, mountField("source", m.Source))
	}
	fields = append(fields, mountField("target", m.Target))
	if readonly {
		fields = append(fields, "readonly")
	}
	return strings.Join(fields, ",")
}

// mountField is key=value as one field of docker's --mount, which reads
// its fields as CSV: quoted, its quotes doubled, when value holds a comma
// or a quote.
func mountField(key, value string) string {
	field := key + "=" + value
	if strings.ContainsAny(value, `,"`) {
		return `"` + strings.ReplaceAll(field, `"`, `""`) + `"`
	}
	return field
}

// restoreWriteLabel labels a write through the stack with its project.
const restoreWriteLabel = "cyfr.restore-write"

// stackRunName names one run through the stack, a read or a write, so its
// container can be ended and removed whatever ends the run early.
func stackRunName(write bool) string {
	var b [6]byte
	rand.Read(b[:])
	if write {
		return "cyfr-restore-write-" + hex.EncodeToString(b[:])
	}
	return "cyfr-snapshot-read-" + hex.EncodeToString(b[:])
}

// stackCall is one run through the stack: its standard input (nil for
// none), the container paths of the mounts it writes (nil for a read,
// which writes none), what consumes its standard output as it arrives
// (nil discards it), and whether it runs on the folders programs keep
// (kept) rather than the cyfr service's storage, or on mounts of its own
// alone (mounts: the link service's volume); the capabilities it holds
// where they are not a read's or a write's own, the settings of its
// environment, and stderr, where its programs' own lines go: they may name
// what a person keeps, so they never reach the terminal. A failed run
// writes them to the command's tool log (keepToolLines) unless the caller
// takes them (mayFail).
type stackCall struct {
	stdin        io.Reader
	writable     []string
	consume      func(io.Reader) error
	kept         bool
	mounts       []composeMount
	capabilities []string
	env          []string
	stderr       *bytes.Buffer
	mayFail      bool
}

// runThroughStack is a read through the stack (runStack) whose standard
// input, when not nil, is stdin.
func (u *updater) runThroughStack(base context.Context, stdin []byte, consume func(io.Reader) error, program string, args ...string) error {
	var in io.Reader
	if stdin != nil {
		in = bytes.NewReader(stdin)
	}
	return u.runStack(base, stackCall{stdin: in, consume: consume}, program, args...)
}

// runStack runs program through the stack as call says, streaming its
// standard input to it and its standard output into call.consume as each
// arrives. The run ends when it has taken and given nothing for
// stackReadStall, or at stackReadBackstop; when consume fails; and when
// its standard input fails, which then is what it answers, so a write is
// never taken for whole from a stream cut short; a standard input that is
// an io.Closer is closed as the run ends. Whatever ends it early,
// its container is ended and removed (access.Call.RemoveOnEnd), by the
// engine's watchdog also when cyfr itself is gone. base is the command's
// context before the stop, which an interrupt ends, and one free of the
// interrupt from the stop on, as every step's there is.
func (u *updater) runStack(base context.Context, call stackCall, program string, args ...string) error {
	// The bounds are read once, here: the watcher below outlives the run
	// by up to a tick.
	stall := stackReadStall
	ctx, cancel := context.WithTimeout(base, stackReadBackstop)
	defer cancel()
	write := call.writable != nil
	what := "read of its storage"
	switch {
	case write && call.kept:
		what = "write of the folders programs keep"
	case call.kept:
		what = "read of the folders programs keep"
	case write:
		what = "write of its storage"
	}
	name := stackRunName(write)
	clock := &progress{at: time.Now()}
	var in *stdinReader
	var stdin io.Reader
	if call.stdin != nil {
		in = &stdinReader{progressReader: progressReader{r: call.stdin, p: clock}, cancel: cancel}
		stdin = in
		if closer, ok := call.stdin.(io.Closer); ok {
			// A producer that stalls leaves docker's copy of the standard
			// input blocked in a read no ending of the process releases
			// (exec's WaitDelay included): ending the run closes it.
			defer context.AfterFunc(ctx, func() { closer.Close() })()
		}
	}
	stderr := call.stderr
	if stderr == nil {
		stderr = &bytes.Buffer{}
	}
	pr, pw := io.Pipe()
	ran := make(chan error, 1)
	go func() {
		err := u.dockerTo(ctx, name, stdin, pw, &cappedWriter{b: stderr, n: toolLinesCap}, stackRunArgs(name, u.config, call, program, args...)...)
		if err != nil {
			pw.CloseWithError(runFailed{err})
		} else {
			pw.Close()
		}
		ran <- err
	}()
	watched := &progressReader{r: pr, p: clock}
	stalled := make(chan struct{})
	go func() {
		tick := time.NewTicker(stall / 10)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				if clock.idle() >= stall {
					close(stalled)
					cancel()
					return
				}
			}
		}
	}()
	consume := call.consume
	if consume == nil {
		consume = func(r io.Reader) error { _, err := io.Copy(io.Discard, r); return err }
	}
	err := consume(watched)
	if err != nil {
		cancel()
	}
	// What follows is read, so the run is never left writing to no one.
	_, _ = io.Copy(io.Discard, pr)
	pr.Close()
	runErr := <-ran
	cancel()
	select {
	case <-stalled:
		return fmt.Errorf("the stack's %s made no progress for %s, so it was ended", what, stall)
	default:
	}
	if in != nil && in.failed() != nil {
		return in.failed()
	}
	switch {
	case err != nil && !errors.As(err, new(runFailed)):
		return err
	case runErr == nil:
		return nil
	}
	failed := fmt.Errorf("the stack's %s through its image %s failed (%v)", what, u.config.image, runErr)
	if noImage(stderr.Bytes()) {
		failed = fmt.Errorf("%w; a stack that never ran may lack the image: run 'cyfr up' or 'docker compose pull cyfr' first", failed)
	}
	if call.mayFail {
		return failed
	}
	return u.keepToolLines(failed, what, stderr.Bytes())
}

// toolLinesCap bounds what a run's programs' own lines may take.
const toolLinesCap = 1 << 20

// cappedWriter keeps the first n bytes written to it and drops the rest.
type cappedWriter struct {
	b *bytes.Buffer
	n int
}

func (w *cappedWriter) Write(p []byte) (int, error) {
	if room := w.n - w.b.Len(); room > 0 {
		w.b.Write(p[:min(len(p), room)])
	}
	return len(p), nil
}

// noImage reports whether docker's lines say the run's image is not on
// this machine.
func noImage(lines []byte) bool {
	return bytes.Contains(lines, []byte("No such image")) || bytes.Contains(lines, []byte("Unable to find image"))
}

// keepToolLines answers failed, with the run's programs' own lines, which
// may name what a person keeps, written to the command's tool log at mode
// 0600 and that file named, never the lines themselves.
func (u *updater) keepToolLines(failed error, what string, lines []byte) error {
	if len(lines) == 0 {
		return failed
	}
	name := u.toolLog
	if name == "" {
		if err := os.Mkdir("backups", 0700); err != nil && !errors.Is(err, fs.ErrExist) {
			return fmt.Errorf("%w; its programs' own lines could not be kept (%v)", failed, err)
		}
		abs, _ := filepath.Abs(filepath.Join("backups", "cyfr-"+u.command+"-"+updateNow().UTC().Format("20060102T150405Z")+".log"))
		u.toolLog = abs
		name = abs
	}
	f, err := openToolLog(name)
	if err == nil {
		_, err = fmt.Fprintf(f, "== the stack's %s\n%s\n", what, u.redactor().Text(string(lines)))
		err = errors.Join(err, f.Close())
	}
	if err != nil {
		return fmt.Errorf("%w; its programs' own lines could not be kept (%v)", failed, err)
	}
	return linesKept{fmt.Errorf("%w; its programs' own lines are in %s", failed, name)}
}

// linesKept is a failure whose programs' own lines a file now holds, so a
// refusal before anything stops says nothing was stopped, not that nothing
// was changed.
type linesKept struct{ error }

func (l linesKept) Unwrap() error { return l.error }

// progress is when a run through the stack last took or gave bytes.
type progress struct {
	mu sync.Mutex
	at time.Time
}

func (p *progress) note() {
	p.mu.Lock()
	p.at = time.Now()
	p.mu.Unlock()
}

func (p *progress) idle() time.Duration {
	p.mu.Lock()
	defer p.mu.Unlock()
	return time.Since(p.at)
}

// stdinReader is a run's standard input: a failure to read it, a stream
// cut short, ends the run at once and is kept, so the run answers it.
type stdinReader struct {
	progressReader
	cancel context.CancelFunc
	mu     sync.Mutex
	err    error
}

func (s *stdinReader) Read(b []byte) (int, error) {
	n, err := s.progressReader.Read(b)
	// A pipe closed on this side is the run's own end (runStack), no
	// failure of what feeds it.
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrClosedPipe) {
		s.mu.Lock()
		if s.err == nil {
			s.err = err
		}
		s.mu.Unlock()
		s.cancel()
	}
	return n, err
}

func (s *stdinReader) failed() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.err
}

// progressReader is r, noting on p when it gives bytes.
type progressReader struct {
	r io.Reader
	p *progress
}

func (p *progressReader) Read(b []byte) (int, error) {
	n, err := p.r.Read(b)
	if n > 0 {
		p.p.note()
	}
	return n, err
}

// runFailed ends a stream when its run failed, so the reader stops at the
// run's failure, which is said, not the stream's.
type runFailed struct{ error }

func (r runFailed) Unwrap() error { return r.error }

// listThroughStack lists dir through the stack, every entry under it, or
// with shallow those directly in it, dir itself first; links are listed,
// never followed.
func (u *updater) listThroughStack(base context.Context, dir string, shallow bool) ([]stackEntry, error) {
	args := []string{dir}
	if shallow {
		args = append(args, "-maxdepth", "1")
	}
	args = append(args, "-printf", `%D %i %y %s %p\0`)
	var entries []stackEntry
	err := u.runThroughStack(base, nil, func(r io.Reader) error {
		records := bufio.NewReader(r)
		for {
			record, err := records.ReadString(0)
			if errors.Is(err, io.EOF) && record == "" {
				return nil
			}
			if err != nil {
				return err
			}
			e, ok := parseStackEntry(strings.TrimSuffix(record, "\x00"))
			if !ok {
				return fmt.Errorf("the stack's listing of %s holds %q, which does not read", dir, record)
			}
			entries = append(entries, e)
		}
	}, "find", args...)
	return entries, err
}

// parseStackEntry reads one record of find's -printf '%D %i %y %s %p'.
func parseStackEntry(record string) (stackEntry, bool) {
	fields := strings.SplitN(record, " ", 5)
	if len(fields) != 5 || len(fields[2]) != 1 || !path.IsAbs(fields[4]) {
		return stackEntry{}, false
	}
	size, err := strconv.ParseInt(fields[3], 10, 64)
	if err != nil {
		return stackEntry{}, false
	}
	return stackEntry{path: path.Clean(fields[4]), kind: fields[2][0], size: size, id: fields[0] + ":" + fields[1]}, true
}

// placeDatabase reads, before anything stops, where the SQLite database
// the service opens is, its links resolved as the server resolves them
// (placeThroughStack), and refuses one that is not there or not a regular
// file. A hosting machine has no database of its own to place.
func (u *updater) placeDatabase() error {
	c := u.config
	if c.enterprise {
		return nil
	}
	real, there, entry, err := u.placeThroughStack(u.ctx, c.dbPath)
	switch {
	case err != nil || !there:
		return fmt.Errorf("The SQLite database %s is not there as the cyfr service sees it, so cyfr %s cannot snapshot it; %s", c.dbPath, u.command, u.unchanged(nothingWasChanged))
	case entry == nil || entry.kind != 'f':
		return fmt.Errorf("The SQLite database %s (%s as the cyfr service sees it) is not a regular file, so cyfr %s cannot snapshot it; %s", c.dbPath, real, u.command, u.unchanged(nothingWasChanged))
	}
	c.dbReal = real
	return nil
}

// placeThroughStack reads where the container path p is as the cyfr
// service sees it: real, its links resolved as the server resolves them
// (realpath -e), and there, whether it resolves; where it does not,
// real is its directory resolved with p's name in it. entry is what the
// stack lists at real (nil for nothing): the file, or the link to nothing
// that did not resolve.
func (u *updater) placeThroughStack(base context.Context, p string) (real string, there bool, entry *stackEntry, err error) {
	resolve := func(p string) (string, error) {
		var out strings.Builder
		err := u.runThroughStack(base, nil, func(r io.Reader) error {
			_, err := io.Copy(&out, io.LimitReader(r, 64<<10))
			return err
		}, "realpath", "-e", "--", p)
		real := strings.TrimSuffix(out.String(), "\n")
		if err == nil && (!path.IsAbs(real) || strings.Contains(real, "\n")) {
			err = fmt.Errorf("realpath answered %q", real)
		}
		return real, err
	}
	real, err = resolve(p)
	there = err == nil
	if !there {
		dir, err := resolve(path.Dir(p))
		if err != nil {
			return "", false, nil, fmt.Errorf("its directory %s is not there as the cyfr service sees it (%v)", path.Dir(p), err)
		}
		real = path.Join(dir, path.Base(p))
	}
	entries, err := u.listThroughStack(base, path.Dir(real), true)
	if err != nil {
		return "", false, nil, err
	}
	if i := slices.IndexFunc(entries, func(e stackEntry) bool { return e.path == real }); i >= 0 {
		entry = &entries[i]
	}
	return real, there, entry, nil
}

// storageEntries lists, with the stack stopped, what a snapshot reads
// and a restore replaces: the storage root, every entry under it, for
// local storage (listing); the SQLite database's own files that are there,
// by their path (trio: the database, its -wal and its -shm, and the names a
// restore stages the database and its log at, stagedNames); and left, the
// identities of the database's files and of the access engine's state,
// which no snapshot's storage holds and no restore's clear removes, by
// which file they are (device and inode), however a mount spells their
// paths. A hosting machine has no such database: its CYFRs' files are the
// storage's own, and trio is empty.
func (u *updater) storageEntries(base context.Context) (listing []stackEntry, trio map[string]stackEntry, left map[string]bool, err error) {
	c := u.config
	if c.storage == "local" {
		if listing, err = u.listThroughStack(base, c.dataPath, false); err != nil {
			return nil, nil, nil, err
		}
	}
	left, trio = map[string]bool{}, map[string]stackEntry{}
	var near []stackEntry
	switch {
	case c.enterprise:
	case c.storage != "local" || !underPath(c.dbReal, c.dataPath):
		if near, err = u.listThroughStack(base, path.Dir(c.dbReal), true); err != nil {
			return nil, nil, nil, err
		}
	default:
		near = listing
	}
	for _, e := range near {
		if e.path == c.dbReal || e.path == c.dbReal+"-wal" || e.path == c.dbReal+"-shm" || slices.Contains(stagedNames(c.dbReal), e.path) {
			trio[e.path] = e
			left[e.id] = true
		}
	}
	for _, e := range listing {
		if slices.Contains(c.state, e.path) {
			// The access engine's state is no part of any snapshot,
			// whatever mount reaches it.
			left[e.id] = true
		}
	}
	return listing, trio, left, nil
}

// readThroughStack writes what the snapshot holds of CYFR's storage into
// the new snapshot directory dir, read through the stack, and answers the
// parts it wrote: database and, when it holds anything, database-wal for
// SQLite, but on a hosting machine (readDatabase), then storage for local
// storage.
func (u *updater) readThroughStack(dir string) ([]string, error) {
	c := u.config
	free := context.WithoutCancel(u.ctx)
	listing, trio, left, err := u.storageEntries(free)
	if err != nil {
		return nil, err
	}
	var parts []string
	if !c.enterprise {
		if parts, err = u.readDatabase(free, dir, trio); err != nil {
			return nil, err
		}
	}
	if c.storage == "local" {
		var list bytes.Buffer
		var skipped []string
		for _, e := range listing {
			if left[e.id] || slices.ContainsFunc(skipped, func(s string) bool { return underPath(e.path, s) }) {
				skipped = append(skipped, e.path)
				continue
			}
			list.WriteString(rootRel(e.path))
			list.WriteByte(0)
		}
		if err := os.Mkdir(filepath.Join(dir, "storage"), 0700); err != nil {
			return nil, err
		}
		root, err := os.OpenRoot(filepath.Join(dir, "storage"))
		if err != nil {
			return nil, err
		}
		defer root.Close()
		w := &stackWriter{c: c, dir: dir, out: u.out, root: c.dataPath, storage: root, made: map[string]bool{".": true}}
		args := []string{"--hard-dereference", "--no-recursion", "--null", "--verbatim-files-from", "-C", "/", "-cf", "-", "-T", "-"}
		if err := u.runThroughStack(free, list.Bytes(), func(r io.Reader) error { return w.writeStorage(tar.NewReader(r)) }, "tar", args...); err != nil {
			return nil, err
		}
		if !w.rootSeen {
			return nil, fmt.Errorf("the stack's read of its storage holds no storage root at %s", c.dataPath)
		}
		parts = append(parts, "storage")
	}
	return parts, nil
}

// readDatabase writes an ordinary machine's SQLite database, and its
// write-ahead log when it holds anything, into the new snapshot directory
// dir, read through the stack from the files trio lists, and answers the
// parts it wrote.
func (u *updater) readDatabase(free context.Context, dir string, trio map[string]stackEntry) ([]string, error) {
	c := u.config
	var parts []string
	db, haveDB := trio[c.dbReal]
	wal, haveWAL := trio[c.dbReal+"-wal"]
	if !haveDB || db.kind != 'f' {
		return nil, fmt.Errorf("the SQLite database %s is no longer a regular file", c.dbReal)
	}
	members := []string{rootRel(c.dbReal)}
	switch {
	case !haveWAL:
		// No write-ahead log is there: none is the database's.
	case wal.kind == 'f' && wal.size == 0:
	case wal.kind == 'f' || wal.kind == 'l':
		// A log reached through a link is read where it leads.
		members = append(members, rootRel(c.dbReal+"-wal"))
	default:
		return nil, fmt.Errorf("the SQLite write-ahead log %s-wal is neither a file nor a link to one", c.dbReal)
	}
	w := &stackWriter{c: c, dir: dir, out: u.out}
	args := append([]string{"--dereference", "--hard-dereference", "-C", "/", "-cf", "-", "--"}, members...)
	if err := u.runThroughStack(free, nil, func(r io.Reader) error { return w.writeDatabase(tar.NewReader(r)) }, "tar", args...); err != nil {
		return nil, err
	}
	if !w.database {
		return nil, fmt.Errorf("the stack's read of its storage holds no SQLite database at %s", c.dbReal)
	}
	parts = append(parts, "database")
	if len(members) > 1 {
		if !w.wal {
			return nil, fmt.Errorf("the stack's read of its storage holds no write-ahead log at %s-wal, which is there", c.dbReal)
		}
		parts = append(parts, "database-wal")
	}
	return parts, nil
}

// hostPart is the snapshot's copy of the host's state on S3 storage
// (stackConfig.hostState), which on local storage the storage root holds.
const hostPart = "host"

// readFolder writes the folder at the container path folder into the new
// snapshot directory dir as part, read through the stack as the storage
// root is (what names it in what it says): the host's state (hostPart),
// or a hosting machine's CYFRs on S3 storage (cyfrsPart), each CYFR's
// database with whatever -wal and -shm lie beside it, read together. The
// part is empty where the folder is not there, as the folders programs
// keep are where their mount is not (readHomes), and refused where it is
// no directory.
func (u *updater) readFolder(dir, part, folder, what string) error {
	c := u.config
	free := context.WithoutCancel(u.ctx)
	if err := os.Mkdir(filepath.Join(dir, part), 0700); err != nil {
		return err
	}
	near, err := u.listThroughStack(free, path.Dir(folder), true)
	if err != nil {
		return err
	}
	i := slices.IndexFunc(near, func(e stackEntry) bool { return e.path == folder })
	switch {
	case i < 0:
		return nil
	case near[i].kind != 'd':
		return fmt.Errorf("%s %s is not a directory", what, folder)
	}
	root, err := os.OpenRoot(filepath.Join(dir, part))
	if err != nil {
		return err
	}
	defer root.Close()
	w := &stackWriter{c: c, dir: dir, out: u.out, root: folder, storage: root, made: map[string]bool{".": true}}
	err = u.runThroughStack(free, nil, func(r io.Reader) error { return w.writeStorage(tar.NewReader(r)) },
		"tar", "--hard-dereference", "-C", "/", "-cf", "-", "--", rootRel(folder))
	if err == nil && !w.rootSeen {
		err = fmt.Errorf("the stack's read of %s holds no folder at %s", what, folder)
	}
	return err
}

// rootRel is the container path p relative to the container's root, as
// tar run with -C / names it.
func rootRel(p string) string { return strings.TrimPrefix(path.Clean(p), "/") }

// underPath reports whether the container path p is root or lies under it.
func underPath(p, root string) bool {
	return p == root || strings.HasPrefix(p, strings.TrimSuffix(root, "/")+"/")
}

// stackWriter writes an archive the stack streamed into the snapshot. The
// archive comes from storage the server and its reagents write, so it
// is untrusted: every entry is placed by its container path, an absolute
// name or one that climbs is refused, the entries of the folder root (the
// storage root, or the host's state) land under the snapshot's part
// through an os.Root (storage), each under a directory this archive made
// (so never through a link it holds, which stays a link), and only files,
// directories and links are written, files 0600 and directories 0700, as
// the copy before it wrote them.
type stackWriter struct {
	c       *stackConfig
	dir     string
	out     io.Writer
	root    string
	storage *os.Root
	// made are the storage directories this archive made, by their path
	// under the root ("." the root itself).
	made                    map[string]bool
	database, wal, rootSeen bool
}

// nextEntry answers the archive's next entry and its container path, or
// io.EOF at its end.
func nextEntry(tr *tar.Reader) (*tar.Header, string, error) {
	h, err := tr.Next()
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, "", io.EOF
		}
		return nil, "", fmt.Errorf("the stack's read of its storage did not read as an archive (%w)", err)
	}
	name := path.Clean(filepath.ToSlash(h.Name))
	if path.IsAbs(name) || name == ".." || strings.HasPrefix(name, "../") {
		return nil, "", fmt.Errorf("the stack's read of its storage holds %q, which lies outside what it was asked for", h.Name)
	}
	return h, "/" + name, nil
}

// writeDatabase writes the database's archive: the database and its
// write-ahead log, each a file, their links followed.
func (w *stackWriter) writeDatabase(tr *tar.Reader) error {
	for {
		h, p, err := nextEntry(tr)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		switch {
		case p == w.c.dbReal && h.Typeflag == tar.TypeReg:
			w.database = true
			err = copyTo(tr, filepath.Join(w.dir, "database"))
		case p == w.c.dbReal+"-wal" && h.Typeflag == tar.TypeReg:
			if h.Size == 0 {
				continue
			}
			w.wal = true
			err = copyTo(tr, filepath.Join(w.dir, "database-wal"))
		default:
			err = fmt.Errorf("the stack's read of the SQLite database holds %s, which is no part of it", p)
		}
		if err != nil {
			return err
		}
	}
}

// writeStorage writes the archive of the folder w.root under the
// snapshot's part.
func (w *stackWriter) writeStorage(tr *tar.Reader) error {
	for {
		h, p, err := nextEntry(tr)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if !underPath(p, w.root) {
			return fmt.Errorf("the stack's read of its storage holds %s, which is no part of a snapshot", p)
		}
		rel := strings.TrimPrefix(strings.TrimPrefix(p, w.root), "/")
		if err := w.storageEntry(h, tr, cmpString(rel, "."), p); err != nil {
			return err
		}
	}
}

// storageEntry writes h at rel under the snapshot's storage directory.
func (w *stackWriter) storageEntry(h *tar.Header, body io.Reader, rel, p string) error {
	if rel == "." {
		if h.Typeflag != tar.TypeDir {
			return fmt.Errorf("the storage root %s is not a directory", p)
		}
		w.rootSeen = true
		return nil
	}
	if !w.made[path.Dir(rel)] {
		return fmt.Errorf("the stack's read of its storage holds %s in no directory it holds before it", p)
	}
	switch h.Typeflag {
	case tar.TypeDir:
		if err := w.storage.Mkdir(rel, 0700); err != nil {
			return err
		}
		w.made[rel] = true
		return nil
	case tar.TypeSymlink:
		return w.storage.Symlink(h.Linkname, rel)
	case tar.TypeReg:
		f, err := w.storage.OpenFile(rel, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		_, err = io.Copy(f, body)
		return errors.Join(err, f.Sync(), f.Close())
	case tar.TypeLink:
		return fmt.Errorf("the stack's read of its storage holds %s as a hard link, which it was asked to archive whole", p)
	default:
		fmt.Fprintf(w.out, "Skipped %s, neither a file, a directory nor a link.\n", p)
		return nil
	}
}

// cmpString is s, or fallback when s is empty.
func cmpString(s, fallback string) string {
	if s != "" {
		return s
	}
	return fallback
}

// stateIn answers the container paths at which the service's binds show
// the project's access state, .cyfr/ (state, a host path with its links
// resolved): where a bind holds it, its place under the bind's target,
// and where a bind is part of it (a folder or a file of .cyfr/ bound on
// its own), the bind's target whole; each bind's source taken as written
// and resolved.
func stateIn(mounts []composeMount, state string) []string {
	var paths []string
	add := func(p string) {
		if !slices.Contains(paths, p) {
			paths = append(paths, p)
		}
	}
	for _, b := range mounts {
		if b.Type != "bind" || b.Source == "" {
			continue
		}
		for _, source := range []string{b.Source, resolvedOr(b.Source)} {
			if rel, err := filepath.Rel(source, state); err == nil && filepath.IsLocal(rel) {
				add(path.Join(b.Target, filepath.ToSlash(rel)))
			} else if rel, err := filepath.Rel(state, source); err == nil && filepath.IsLocal(rel) {
				add(path.Clean(b.Target))
			}
		}
	}
	return paths
}

// resolvedOr is p with its links resolved, or p where they do not resolve.
func resolvedOr(p string) string {
	if resolved, err := filepath.EvalSymlinks(p); err == nil {
		return resolved
	}
	return p
}
