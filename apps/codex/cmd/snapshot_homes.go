// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"hash/maphash"
	"io"
	"io/fs"
	"os"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/codex/internal/access"
)

// The folders programs keep (a person's disk on the Locus service's
// kept-homes mount, in the folder there of the CYFR they are a person of: a
// folder, or a sparse image where the machine gives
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

// keptClearCapabilities and keptWriteCapabilities are what a restore's
// two writes of the folders programs keep hold, each shown needed by run:
// the clear holds DAC_OVERRIDE alone, to enter and empty a folder only its
// person's uid may. The extraction holds CHOWN, to give each entry its
// owner and group; DAC_OVERRIDE, since tar makes a folder with its own
// closed mode (a Go module cache's 0555, a 0000 or 0500 folder) and gives
// a finished folder its owner before a later name of a file lands in it,
// and root then may not write into or pass it without; FOWNER, to set the
// mode of an entry it has given to another uid, without which it fails;
// and FSETID, to keep a set-group-id bit on an entry whose group the
// container's root is not in, which the kernel otherwise drops without a
// word.
var (
	keptClearCapabilities = []string{"DAC_OVERRIDE"}
	keptWriteCapabilities = []string{"CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID"}
)

// keptNameMax is the longest name under keptRoot, as the read's tar and
// find spell it from there (./<home>/<person>/work/...), that the restore's
// extraction writes back: measured with the image's GNU tar 1.35, a file
// or folder of 4,095 bytes comes back and one of 4,096 fails ("File name
// too long"), the kernel's PATH_MAX of 4,096 with its NUL. A snapshot
// refuses a longer one (longNames). A variable so a test sets it.
var keptNameMax = 4095

// keptHomes is the Locus service's kept-homes mount as docker mounts it,
// and, for a named volume, its name in the compose file.
type keptHomes struct {
	mount  composeMount
	volume string
}

// keptIn answers the kept-homes mount of the configuration's Locus
// service, the service that mounts something at keptRoot, whatever image
// it runs (a release's, or one built from the tree), or nil when no
// service of the configuration does; problem says why a mount there is
// one no snapshot can hold.
func keptIn(config composeConfig) (kept *keptHomes, problem string) {
	names := make([]string, 0, len(config.Services))
	for name := range config.Services {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		mounts, err := config.Services[name].mounts()
		if err != nil {
			return nil, err.Error() + "; nothing was changed"
		}
		i := slices.IndexFunc(mounts, func(m composeMount) bool { return path.Clean(m.Target) == keptRoot })
		if i < 0 {
			continue
		}
		declared := mounts[i]
		resolved := config.resolve([]composeMount{declared})
		if (declared.Type != "volume" && declared.Type != "bind") || len(resolved) != 1 || resolved[0].Type == "tmpfs" {
			return nil, fmt.Sprintf("the Locus service %s keeps the folders programs keep on a %s mount at %s, which no snapshot can hold", name, cmp.Or(declared.Type, "nameless"), keptRoot)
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
// directory dir as its part homes, read through the stack: an empty
// archive where the mount is not there yet, since a read of it would make
// it. It returns the exact byte size and lowercase SHA-256 digest of the
// written archive. It refuses, before it reads them, folders holding a name
// no restore can write back (longNames), and says how many sockets it left
// out, which no archive holds.
func (u *updater) readHomes(dir string) (int64, string, error) {
	fmt.Fprintln(u.out, "Reading the folders programs keep...")
	target := dir + string(os.PathSeparator) + "homes"
	free := context.WithoutCancel(u.ctx)
	if !u.keptPresent {
		var empty bytes.Buffer
		if err := tar.NewWriter(&empty).Close(); err != nil {
			return 0, "", err
		}
		data := empty.Bytes()
		if err := writeNewFile(target, data); err != nil {
			return 0, "", err
		}
		sum := sha256.Sum256(data)
		return int64(len(data)), hex.EncodeToString(sum[:]), nil
	}
	var lines bytes.Buffer
	h := sha256.New()
	var size int64
	err := u.runStack(free, stackCall{kept: true, stderr: &lines, consume: func(r io.Reader) error {
		return copyTo(&countingHashReader{r: r, hash: h, n: &size}, target)
	}}, "tar", "--sparse", "--numeric-owner", "--format=posix", "-C", keptRoot, "-cf", "-", ".")
	if err != nil {
		return 0, "", err
	}
	if n := bytes.Count(lines.Bytes(), []byte(": socket ignored\n")); n > 0 {
		fmt.Fprintf(u.out, "Left out %d socket%s of the folders programs keep, which no snapshot holds.\n", n, map[bool]string{true: "", false: "s"}[n == 1])
	}
	return size, hex.EncodeToString(h.Sum(nil)), nil
}

// countingHashReader is r, with the digest and the count of what it gave.
type countingHashReader struct {
	r    io.Reader
	hash hash.Hash
	n    *int64
}

func (c *countingHashReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if n > 0 {
		c.hash.Write(p[:n])
		*c.n += int64(n)
	}
	return n, err
}

// sha256Hex is a SHA-256 digest as snapshot.json records one.
var sha256Hex = regexp.MustCompile(`^[0-9a-f]{64}$`)

// homesFault is why the archive of the folders programs keep cannot be put
// back. What is said of it names nothing in those folders; named is the entry
// it is of, which the command's tool log alone keeps (keepNamed).
type homesFault struct{ rule, named string }

func (f homesFault) Error() string { return "its archive of the folders programs keep " + f.rule }

// keepNamed answers err with the name a homesFault in it is of kept in the
// command's tool log.
func (u *updater) keepNamed(err error) error {
	var fault homesFault
	if !errors.As(err, &fault) || fault.named == "" {
		return err
	}
	return u.keepToolLines(err, "archive of the folders programs keep "+fault.rule, []byte(strconv.Quote(fault.named)))
}

// checkHomes reads the archive of the folders programs keep whole and refuses
// one that is not of size bytes with digest as its SHA-256, or that its
// restore, GNU tar as root in a container that holds the kept-homes mount
// alone, would stop in the middle of once the folders are cleared: it has to be
// a whole archive, its end included, of entries that tar writes there
// (keptEntries). The names in it are Linux's, whatever this machine is: any
// byte but a slash and a zero may be in one.
func checkHomes(f io.Reader, size int64, digest string) error {
	var read int64
	hashed := &countingHashReader{r: bufio.NewReaderSize(f, 1<<20), hash: sha256.New(), n: &read}
	archive := &endReader{r: hashed}
	entries := keptEntries{seed: maphash.MakeSeed(), kinds: map[uint64]byte{}}
	tr := tar.NewReader(archive)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return homesFault{rule: fmt.Sprintf("is damaged (%v)", err)}
		}
		if err := entries.add(h); err != nil {
			return err
		}
	}
	// The end of an archive is two blocks of zeros, and zeros alone follow:
	// a reader that met the file's own end first read no such two.
	if archive.ended {
		return homesFault{rule: "is cut short"}
	}
	rest := make([]byte, 32<<10)
	for {
		n, err := archive.Read(rest)
		if len(bytes.Trim(rest[:n], "\x00")) > 0 {
			return homesFault{rule: "goes on after its end"}
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return homesFault{rule: fmt.Sprintf("does not read (%v)", err)}
		}
	}
	if read != size {
		return homesFault{rule: fmt.Sprintf("is %d bytes, and snapshot.json records %d", read, size)}
	}
	if hex.EncodeToString(hashed.hash.Sum(nil)) != digest {
		return homesFault{rule: "is not the one snapshot.json records (homes_sha256)"}
	}
	return nil
}

// endReader is r, noting when a read met its end.
type endReader struct {
	r     io.Reader
	ended bool
}

func (e *endReader) Read(p []byte) (int, error) {
	n, err := e.r.Read(p)
	e.ended = e.ended || errors.Is(err, io.EOF)
	return n, err
}

// keptEntries are the entries of an archive so far, each its kind (tar's type)
// by the hash of its path: a person's folder can hold millions.
type keptEntries struct {
	seed  maphash.Seed
	kinds map[uint64]byte
}

// add refuses the entry h where tar would not write it, and notes it: one
// outside of the folder it is written in or of a longer name than it writes,
// one in or linked to what is no folder or no file of the archive before it,
// and one that is no file, folder, link or fifo. A character device 0:0 is
// none of a machine's: it is how an overlay marks a name as gone, which any
// account may make.
func (k keptEntries) add(h *tar.Header) error {
	if h.Typeflag == tar.TypeXGlobalHeader {
		return nil
	}
	name, inside := keptName(h.Name)
	if !inside {
		return homesFault{"holds an entry outside of them", h.Name}
	}
	if len(strings.TrimSuffix(h.Name, "/")) > keptNameMax {
		return homesFault{"holds a path too long to be written back", h.Name}
	}
	for at := path.Dir(name); at != "."; at = path.Dir(at) {
		if kind, there := k.kinds[k.hash(at)]; there && kind != tar.TypeDir {
			return homesFault{"holds an entry in what is no folder", h.Name}
		}
	}
	switch h.Typeflag {
	case tar.TypeReg, tar.TypeDir, tar.TypeSymlink, tar.TypeFifo:
	case tar.TypeLink:
		target, _ := keptName(h.Linkname)
		if kind, there := k.kinds[k.hash(target)]; !there || kind == tar.TypeDir {
			return homesFault{"holds a second name of a file that is not in it", h.Name}
		}
	default:
		if h.Typeflag != tar.TypeChar || h.Devmajor != 0 || h.Devminor != 0 {
			return homesFault{"holds a device, or a kind of entry no restore writes", h.Name}
		}
	}
	k.kinds[k.hash(name)] = h.Typeflag
	return nil
}

func (k keptEntries) hash(name string) uint64 { return maphash.String(k.seed, name) }

// keptName is the archive's name spelled one way, and whether it lies in the
// folder the archive is of.
func keptName(name string) (string, bool) {
	inside := name != "" && !path.IsAbs(name) && !slices.Contains(strings.Split(name, "/"), "..")
	return path.Clean(name), inside
}

// keptThere reports whether the kept-homes mount's volume or folder is
// there: a run through the stack would make a volume that is not, without
// compose's labels, and a bind's missing folder fails it. Only docker's
// own answer that there is no such volume, or a folder that does not
// exist, reads as not there; any other failure is an error, since a
// snapshot taken as if the folders were not there would empty every
// person's folders when it is put back.
func (u *updater) keptThere(ctx context.Context) (bool, error) {
	k := u.config.kept
	if k.mount.Type == "bind" {
		_, err := os.Stat(k.mount.Source)
		switch {
		case err == nil:
			return true, nil
		case errors.Is(err, fs.ErrNotExist):
			return false, nil
		}
		return false, fmt.Errorf("cyfr %s cannot tell whether the folder %s, which holds the folders programs keep, is there (%v)", u.command, k.mount.Source, err)
	}
	ctx, cancel := context.WithTimeout(ctx, composeRunTimeout)
	defer cancel()
	var lines bytes.Buffer
	err := u.dockerTo(ctx, "", nil, io.Discard, &cappedWriter{b: &lines, n: toolLinesCap}, "volume", "inspect", "--format", "{{.Name}}", k.mount.Source)
	switch {
	case err == nil:
		return true, nil
	case bytes.Contains(bytes.ToLower(lines.Bytes()), []byte("no such volume")):
		return false, nil
	}
	return false, u.keepToolLines(fmt.Errorf("docker could not say whether the volume %s, which holds the folders programs keep, is there (%v)", k.mount.Source, err), "look for the volume "+k.mount.Source, lines.Bytes())
}

// keptReady reads, before a snapshot's first part, whether the folders
// programs keep are there (keptPresent) and, where they are, refuses
// folders that hold a name no restore can write back (longNames); a
// refusal is a keptRefused.
func (u *updater) keptReady(ctx context.Context) error {
	if u.config.kept == nil {
		return nil
	}
	there, err := u.keptThere(ctx)
	if err == nil && there {
		err = u.longNames(ctx)
	}
	if err != nil {
		return keptRefused{err}
	}
	u.keptPresent = there
	return nil
}

// checkKept is keptReady before the stop, where a refusal stops nothing;
// the snapshot's own after the stop stays the authority, since a name can
// be made in between.
func (u *updater) checkKept() error {
	err := u.keptReady(u.ctx)
	switch {
	case err == nil:
		return nil
	case errors.As(err, new(linesKept)):
		return fmt.Errorf("%v; nothing was stopped", err)
	}
	return fmt.Errorf("%v; %s", err, u.unchanged(nothingWasStopped))
}

// keptRefused is a refusal of what a snapshot is taken of, the folders programs
// keep or what a restore would not take back (checkTaken): the update then
// starts the stack it stopped, as the backup does, since nothing was changed.
type keptRefused struct{ error }

func (k keptRefused) Unwrap() error { return k.error }

// longNames refuses folders programs keep that hold a name longer than
// keptNameMax, which the read would archive and no restore could write
// back. find, in the C locale so every byte counts as one, prints only
// such names; each is told by the person's folder it lies in, and that
// person by the athanor the keeper's own record for the folder names, never
// by anything inside it.
func (u *updater) longNames(ctx context.Context) error {
	var found bytes.Buffer
	err := u.runStack(ctx, stackCall{kept: true, env: []string{"LC_ALL=C"}, consume: func(r io.Reader) error {
		_, err := io.Copy(&cappedWriter{b: &found, n: toolLinesCap}, r)
		return err
	}}, "find", keptRoot, "-mindepth", "1", "-regextype", "posix-extended", "-regex", fmt.Sprintf(".{%d,}", keptNameMax+len(keptRoot)), "-printf", `%p\0`)
	if err != nil {
		return err
	}
	if found.Len() == 0 {
		return nil
	}
	var folders []string
	for _, name := range bytes.Split(found.Bytes(), []byte{0}) {
		rel, ok := strings.CutPrefix(string(name), keptRoot+"/")
		if !ok {
			continue
		}
		if folder := keptFolder(rel); !slices.Contains(folders, folder) {
			folders = append(folders, folder)
		}
	}
	var whose []string
	for _, folder := range folders {
		whose = append(whose, u.keptOwner(ctx, folder))
	}
	return fmt.Errorf("the folders programs keep hold a path too long for a restore to put back, in %s; remove it, or reset that program's folder (Reset folder on its program), then run 'cyfr %s' again", strings.Join(whose, " and in "), u.command)
}

// keptFolder is the person's folder that rel, a name under keptRoot, is in
// or is: "" for a name that is in none.
func keptFolder(rel string) string {
	return strings.TrimSuffix(personFolder.FindString(rel), "/")
}

// keptOwner names the person whose kept folder folder is (keptFolder): the
// athanor the keeper's record for it names, which is in .disks beside it, where
// that record is there, no larger
// than the keeper writes one, and names an athanor's id (athanorID) whose
// folder name it is; else that the keeper has no record of it. An edited
// record restored from an edited archive can hold any text: only an id of
// the grammar is said, and the grammar bounds the length and the bytes,
// not the words.
func (u *updater) keptOwner(ctx context.Context, folder string) string {
	unknown := "a folder the keeper has no record of"
	if folder == "" {
		return unknown
	}
	beside, name := path.Split(folder)
	var record bytes.Buffer
	err := u.runStack(ctx, stackCall{kept: true, mayFail: true, consume: func(r io.Reader) error {
		tr := tar.NewReader(r)
		h, err := tr.Next()
		if err != nil {
			return err
		}
		if h.Size > keptRecordMax {
			return errors.New("the record is larger than the keeper writes one")
		}
		_, err = io.Copy(&record, io.LimitReader(tr, keptRecordMax))
		return err
	}}, "tar", "-C", keptRoot, "-cf", "-", "--", beside+".disks/"+name+".json")
	var disk struct {
		Athanor string `json:"athanor"`
	}
	if err != nil || json.Unmarshal(record.Bytes(), &disk) != nil || !athanorID.MatchString(disk.Athanor) {
		return unknown
	}
	if sum := sha256.Sum256([]byte(disk.Athanor)); hex.EncodeToString(sum[:]) != name {
		return unknown
	}
	return "the kept folder of athanor " + strconv.Quote(disk.Athanor)
}

// athanorID is an athanor's id as every Locus wire gives it and the keeper
// records it: 1 to 256 printable ASCII bytes, no space. The keeper
// and the runner hold the same grammar, each to
// contracts/vectors/keeper_protocol.json's athanor_ids.
var athanorID = regexp.MustCompile(`^[\x21-\x7E]{1,256}$`)

// keptRecordMax is the most a disk's record may be: the keeper reads no
// larger one (maxRecordBytes, apps/locus/keeper/internal/home/disk.go).
const keptRecordMax = 1 << 20

// personFolder is a person's folder at the start of a name under keptRoot: the
// SHA-256 of their athanor's id, in lowercase hex, in the folder of their home,
// by its id. A home whose keeper gives none a folder of its own has them in
// keptRoot itself, as an update finds the ones of the release it leaves.
var personFolder = regexp.MustCompile(`^(?:[a-z2-7]{16}/)?[0-9a-f]{64}(?:/|$)`)

// makeKeptSource makes the folder a bind the folders programs keep are on is
// mounted from, as the person, where it is not there.
func (r *restorer) makeKeptSource() error {
	k := r.config.kept
	if k == nil || k.mount.Type != "bind" {
		return nil
	}
	made, err := makeAbsent(k.mount.Source)
	r.made = append(r.made, made...)
	if err != nil {
		return fmt.Errorf("cyfr restore could not make %s, the folder the folders programs keep are mounted from, which is not there (%v)", k.mount.Source, err)
	}
	return nil
}

// writeHomes puts the snapshot's folders programs keep back: the archive that
// was checked, by the same open file; the kept-homes
// volume made where it is not there (keptPresent, read before anything
// was replaced), as compose would make it; then
// everything on the mount removed and the part extracted onto it, both
// through the stack. Each is whole or fails, so a restore run again after
// a failure puts the part back from the start.
func (r *restorer) writeHomes() error {
	k, homes := r.config.kept, r.snap.own.homes
	if _, err := homes.Seek(0, io.SeekStart); err != nil {
		return err
	}
	if k.mount.Type == "volume" && !r.keptPresent {
		ctx, cancel := r.detached(composeRunTimeout)
		_, err := r.dockerOutput(ctx, "volume", "create",
			"--label", "com.docker.compose.project="+access.ProjectName("."),
			"--label", "com.docker.compose.volume="+k.volume, k.mount.Source)
		cancel()
		if err != nil {
			return fmt.Errorf("docker could not make the volume %s, which holds the folders programs keep (%v)", k.mount.Source, err)
		}
	}
	free := context.WithoutCancel(r.ctx)
	writable := []string{keptRoot}
	if err := r.runStack(free, stackCall{kept: true, writable: writable, capabilities: keptClearCapabilities}, "find", keptRoot, "-mindepth", "1", "-delete"); err != nil {
		return err
	}
	return r.runStack(free, stackCall{kept: true, writable: writable, capabilities: keptWriteCapabilities, stdin: homes},
		"tar", "-x", "-f", "-", "-C", keptRoot, "--numeric-owner", "--same-owner", "--same-permissions")
}

// checkRoom refuses, before anything stops, a snapshot the disk that holds
// backups/ has not the room for: what it reads through the stack, the
// folders programs keep and data/ with the home's database in it, each as
// many bytes as it takes on its own disk (du), and a twentieth more for the
// archives' own records and the few kilobytes of the parts written from the
// host's own files (the scaffold, .env and the compose file). A part that is
// not there measures nothing: du names it and still prints its total.
func (u *updater) checkRoom() error {
	c := u.config
	type need struct {
		what  string
		bytes uint64
	}
	var needs []need
	measured := true
	measure := func(what string, kept bool, path string) {
		if !measured {
			return
		}
		bytes, err := u.duThroughStack(kept, path)
		if err != nil {
			measured = false
			fmt.Fprintf(u.out, "cyfr %s could not measure the room the snapshot needs (%v), so it goes on without that check.\n", u.command, err)
			return
		}
		needs = append(needs, need{what, bytes})
	}
	// A mount that is not there yet holds nothing, and a run on it would
	// make it (checkKept read which).
	if c.kept != nil && u.keptPresent {
		measure("the folders programs keep", true, keptRoot)
	}
	measure("the storage root", false, c.dataPath)
	if !measured {
		return nil
	}
	var total uint64
	for _, n := range needs {
		total += n.bytes
	}
	total += total / 20
	where := snapshotsFolder
	if _, err := os.Stat(where); errors.Is(err, fs.ErrNotExist) {
		where = "."
	}
	free, err := freeBytes(where)
	if err != nil {
		return fmt.Errorf("cyfr %s could not read how much room the disk that holds backups/ has (%v); %s", u.command, err, u.unchanged(nothingWasChanged))
	}
	if total <= free {
		return nil
	}
	var parts []string
	for _, n := range needs {
		parts = append(parts, n.what+" "+sizeWords(n.bytes))
	}
	return fmt.Errorf("The snapshot needs about %s in backups/ (%s), and the disk that holds backups/ has %s free; %s. Free at least %s there and run 'cyfr %s' again",
		sizeWords(total), strings.Join(parts, ", "), sizeWords(free), u.unchanged(nothingWasStopped), sizeWords(total-free), u.command)
}

// duThroughStack answers how many bytes the container path path takes on
// its disk, each entry counted once (du -s -c), read through the stack:
// the folders programs keep with kept, CYFR's own folders without.
// du prints its total also when an entry vanished under it, which a
// running program's files do, and exits non-zero then: a total printed is
// the answer, whatever the exit.
func (u *updater) duThroughStack(kept bool, path string) (uint64, error) {
	var last string
	var lines bytes.Buffer
	err := u.runStack(u.ctx, stackCall{kept: kept, stderr: &lines, mayFail: true, consume: func(r io.Reader) error {
		scan := bufio.NewScanner(io.LimitReader(r, 1<<20))
		for scan.Scan() {
			last = scan.Text()
		}
		return scan.Err()
	}}, "du", "-s", "-c", "-B1", "--", path)
	field, label, _ := strings.Cut(last, "\t")
	if total, perr := strconv.ParseUint(field, 10, 64); perr == nil && label == "total" {
		return total, nil
	}
	if err == nil {
		err = errors.New("du printed no total")
	}
	return 0, u.keepToolLines(err, "measure of the room the snapshot needs", lines.Bytes())
}

// sizeWords is n bytes for reading: GiB with one decimal from 1 GiB on,
// else whole MiB, rounded up.
func sizeWords(n uint64) string {
	if n >= 1<<30 {
		return strconv.FormatFloat(float64(n)/(1<<30), 'f', 1, 64) + " GiB"
	}
	return strconv.FormatUint((n+(1<<20)-1)>>20, 10) + " MiB"
}
