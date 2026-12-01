// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package builds is the builds role's builder: it takes a build request as
// the builds wire reads it (package builderprotocol) and answers output
// files, or the wire's refusal for why there are none, as Locus.Builder
// does, which it replaces.
//
// # How a build runs
//
// Prepare checks a read request and packs it, running nothing but the
// toolchain's probe: the sources a language needs, the toolchain, wac for
// a reagent that embeds libraries, the Cargo seed, the host's WIT a
// reagent compiles against. What the wire's reader refused already (the
// pairing of language and type, sources none or inputs past their bounds,
// an unsafe path, a library's shape) is not checked again: a Request is
// what builderprotocol.ReadRequest answered.
//
// A build is one POSIX shell script, one of the three files under
// scripts/, which Locus.Builder reads too while both builders exist. Its
// sources, for a reagent with the canonical Cargo.toml (Template) where
// they carry none of their own and cyfr:host's WIT files at
// wit/deps/cyfr-host/ where they carry none there, reach it as a tar
// archive on its standard
// input, extracted into $HOME/src. The toolchain runs there with
// CARGO_HOME and the npm cache under $HOME, writing to its standard error,
// which is the build's log (log.go). Its products leave as a ustar archive
// on its standard output: the reagent, the Cargo.lock it used and the
// crate's WIT folder it compiled against, or a tincture's dist/. That archive is untrusted and is read as it arrives
// (archive.go), a piece at a time, by the output stream (outputs): only
// its regular files are read, each name a safe relative path, and its
// files and bytes held to the wire's output bounds, each file's name, the
// count and the total checked from its header before any of its bytes
// leave. Each piece of an output file leaves at once as an output line,
// handed on and taken before the next piece is read, with the file's
// running digest kept; nothing of a file is held here, and a file of no
// bytes leaves no line, its result naming it alone. Output past a bound is
// refused as failed, its reason said on a progress line, after whatever
// lines went before it, which the client then keeps nothing of, never
// truncated.
//
// # A reagent that embeds libraries
//
// A reagent's request may name the libraries it embeds
// (Prima.Manifest.Embeds), each its bytes and its own package's WIT. The
// build lays the Nth library's WIT, in the request's order, at
// wit/deps/embeds-N/, where the reagent's world imports it as any WIT
// dependency, and its bytes beside them in the archive, which the script
// moves to $HOME/libraries/N.wasm, out of the crate's sources, before
// Cargo runs. Sources that already hold one of those folders are refused
// malformed: the build's layout is not theirs to shadow. Once Cargo has
// built the crate's component, the script composes it with wac, `wac plug`
// with each library as a plug in the request's order, as the build's uid
// in its home like Cargo; the composed component is the reagent.wasm the
// build answers. wac is found on the PATH as cargo is, and a build with
// libraries where it is not is refused unavailable before anything runs.
// A build without libraries runs and answers as one did before libraries
// were named, and needs no wac.
//
// # What a build sees
//
// The keeper's HOME, TMPDIR, USER, LOGNAME and PATH, and of the role's
// environment only RUSTUP_HOME, LANG and LC_ALL (environment); the Cargo
// seed, a read-only Cargo home whose registry cache is copied into the
// build's own; and the network, through which crates.io and the npm
// registry resolve its dependencies. A Rust build carrying a Cargo.lock
// builds --locked to it, and one carrying none, or asked to resolve,
// resolves one. A tincture builds only from its lockfile: one without
// package-lock.json beside its package.json is refused before anything
// runs, and npm ci installs exactly what the lockfile pins. Install
// scripts run, as the build itself does, under the build's uid, in its
// home, with the environment above, which carries no credential.
package builds

import (
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"hash"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// The build's three scripts, which Locus.Builder reads from the same
// files: one definition while both builders exist.
var (
	// reagentScript builds a reagent: $1 its WASM's file name, $2 the
	// Cargo seed ("" for none), $3 "--locked" or "", and, for a reagent
	// that embeds libraries, $4 their count (none given for none).
	//go:embed scripts/reagent.sh
	reagentScript string
	// tinctureScript builds a tincture: $1 the notices script, $2 the
	// notices file's name. npm ci installs exactly what the lockfile pins,
	// and refuses a lockfile out of step with package.json; install
	// scripts run, under the build's uid and its environment, which holds
	// no credential.
	//go:embed scripts/tincture.sh
	tinctureScript string
	// noticesScript writes the notices a tincture's bundle keeps: every
	// package the lockfile installs for runtime (not dev), its name,
	// version, declared license and the text of its license and notice
	// files, into dist/third-party-notices.json. A build that ships none
	// writes nothing, and one whose own output already carries the file
	// keeps its own.
	//go:embed scripts/notices.js
	noticesScript string
)

const (
	// noticesFile is the notices' file in a tincture's dist/.
	noticesFile = "third-party-notices.json"
	// libraryWasm is a library's bytes' name in its WIT's folder of the
	// source archive: no WIT file's name (builderprotocol's .wit names), so
	// it shadows none, and the script moves it out before Cargo runs.
	libraryWasm = "library.wasm"
	// packageManifest and lockfile are the npm manifest and the lockfile a
	// tincture installs from (Compendium.Tincture.Rules.lockfile/0 names
	// the same file on the control plane).
	packageManifest = "package.json"
	lockfile        = "package-lock.json"
)

// What a build holds of its output at most, beside the plan it runs, which
// the builds role's count grants it whole (HeldBytes).
const (
	// envelopeBytes is a line's envelope at most, beside what it carries.
	envelopeBytes = 256
	// readBytes is a read of its relay and the frame it may end inside.
	readBytes = 2 * (frame.HeaderSize + frame.MaxPayload)
	// progressBytes is the progress lines one log line makes, each piece's
	// message escaped at most six times over.
	progressBytes = 2 * (6*builderprotocol.MaxLineBytes + envelopeBytes)
	// outputLineBytes is one output line: a frame's bytes in base64 under
	// the longest path escaped.
	outputLineBytes = 4*((frame.MaxPayload+2)/3) + 2*builderprotocol.MaxOutputPathBytes + envelopeBytes
	// sentBytes is what it keeps of each file sent.
	sentBytes = builderprotocol.MaxOutputFiles * (builderprotocol.MaxOutputPathBytes + envelopeBytes)
	// HeldBytes is the most a build holds of its output while it runs and
	// answers (Locus.Builder.held_bytes/0): a read of its relay and the
	// frame it may end inside, the log's line not yet ended, the progress
	// lines one log line makes, one output line, what it keeps of each
	// file sent, and its result line. Nothing of a file is held.
	HeldBytes = readBytes + builderprotocol.MaxLineBytes + progressBytes + outputLineBytes + sentBytes +
		builderprotocol.MaxResultLineBytes
	// maxOutputArchiveBytes is the most of a build's standard output read:
	// the output archive adds headers, padding and a Cargo.lock to its
	// files.
	maxOutputArchiveBytes = builderprotocol.MaxOutputBytes + 4*1024*1024
)

// Refused is a build answered by the wire's refusal. Its message names the
// refusal's class alone.
type Refused struct{ Refusal builderprotocol.Refusal }

func (r *Refused) Error() string { return "builds: the build is refused as " + r.Refusal.Class() }

func malformed(sentence string) error {
	return &Refused{builderprotocol.Malformed(sentence)}
}

func unavailable(sentence string) error {
	return &Refused{builderprotocol.Unavailable(sentence)}
}

// Options are what a build is prepared with beside its request.
type Options struct {
	// CargoSeed is the Cargo home whose registry a Rust build starts with
	// (LOCUS_BUILDS_CARGO_SEED), "" for none.
	CargoSeed string
}

// Plan is a checked and packed build, ready to run: what it runs and with
// what, its source archive, the reagent's WASM file name, and the line its
// compiling stage is said with.
type Plan struct {
	language   string
	targetType string
	argv       []string
	env        map[string]string
	archive    []byte
	wasm       string
	announce   string
}

// Prepare checks req and packs it, running nothing but the toolchain's
// probe (Locus.Builder.prepare/1), under ctx: the plan; a *Refused,
// malformed for sources that do not make a build of the language and
// unavailable for a toolchain, wac, a Cargo seed or the WIT this machine
// lacks; or ctx's error, where ctx ended while the probe ran (available):
// its deadline, context.DeadlineExceeded, or its cancel. Only a reagent
// embeds libraries: a tincture's request that names some builds without
// them.
func Prepare(ctx context.Context, req builderprotocol.Request, o Options) (*Plan, error) {
	sources := make(map[string][]byte, len(req.Sources))
	for _, s := range req.Sources {
		sources[s.Path] = s.Bytes
	}
	if err := required(sources, req.Language); err != nil {
		return nil, err
	}
	if req.Language == "rust" {
		if err := unshadowed(sources, len(req.Libraries)); err != nil {
			return nil, err
		}
	}
	ok, err := available(ctx, req.Language)
	switch {
	case err != nil:
		return nil, err
	case !ok:
		return nil, unavailable("the " + req.Language + " toolchain is not installed in this image")
	}
	if req.Language == "rust" && len(req.Libraries) > 0 && !composerAvailable() {
		return nil, unavailable(noComposer)
	}
	env := environment(os.Getenv)
	if req.Language == "rust" {
		return rustPlan(req, sources, env, o)
	}
	archive, err := packed(sources)
	if err != nil {
		return nil, err
	}
	return &Plan{
		language: req.Language, targetType: req.TargetType, env: env, archive: archive,
		argv:     []string{"/bin/sh", "-c", tinctureScript, "locus-build", noticesScript, noticesFile},
		announce: "Building tincture (npm ci && npm run build)...",
	}, nil
}

// required refuses sources that lack what their language's build needs.
func required(sources map[string][]byte, language string) error {
	switch {
	case language == "rust" && !has(sources, "src/lib.rs"):
		return malformed("a rust build needs src/lib.rs among its sources")
	case language == "javascript" && !has(sources, packageManifest):
		return malformed("a javascript build needs " + packageManifest + " among its sources")
	// A tincture builds only from its lockfile: a build without one would
	// install whatever the registry answers on the day.
	case language == "javascript" && !has(sources, lockfile):
		return malformed("a javascript build needs " + lockfile + " beside " + packageManifest +
			": a tincture builds only from its lockfile")
	}
	return nil
}

func has(sources map[string][]byte, path string) bool {
	_, ok := sources[path]
	return ok
}

// embedsDir is the folder the build lays the nth library's WIT in, from 1
// in the request's order.
func embedsDir(n int) string { return "wit/deps/embeds-" + strconv.Itoa(n) }

// unshadowed refuses sources that hold the folder of one of the request's
// libraries, or a file at its name, by the path as PathSafety reads it:
// the least such path in byte order is named.
func unshadowed(sources map[string][]byte, libraries int) error {
	paths := make([]string, 0, len(sources))
	for path := range sources {
		paths = append(paths, path)
	}
	slices.Sort(paths)
	for _, path := range paths {
		named := canonical(path)
		for n := 1; n <= libraries; n++ {
			if dir := embedsDir(n); named == dir || strings.HasPrefix(named, dir+"/") {
				return malformed("the sources hold " + path + ", but " + dir +
					"/ is where the build lays the WIT of a library the reagent embeds")
			}
		}
	}
	return nil
}

// rustPlan is a reagent's plan: the sources less their lock when asked to
// resolve, their own Cargo.toml or the template, the host's WIT where they
// carry none of their own, each library's WIT and bytes in its folder, the
// Cargo seed, and the WASM named after its crate.
func rustPlan(req builderprotocol.Request, sources map[string][]byte, env map[string]string, o Options) (*Plan, error) {
	if req.Resolve {
		delete(sources, "Cargo.lock")
	}
	manifest, own := sources["Cargo.toml"]
	if !own {
		manifest = []byte(Template)
	}
	wasm := crateName(string(manifest)) + ".wasm"
	locked := ""
	if has(sources, "Cargo.lock") {
		locked = "--locked"
	}
	wits, err := witFiles(sources)
	if err != nil {
		return nil, err
	}
	seed, err := cargoSeed(o.CargoSeed)
	if err != nil {
		return nil, err
	}
	sources["Cargo.toml"] = manifest
	for _, w := range wits {
		sources[w.Path] = []byte(w.Text)
	}
	argv := []string{"/bin/sh", "-c", reagentScript, "locus-build", wasm, seed, locked}
	for i, l := range req.Libraries {
		dir := embedsDir(i+1) + "/"
		for _, w := range l.Wit {
			sources[dir+w.Path] = w.Bytes
		}
		sources[dir+libraryWasm] = l.Wasm
	}
	if len(req.Libraries) > 0 {
		argv = append(argv, strconv.Itoa(len(req.Libraries)))
	}
	archive, err := packed(sources)
	if err != nil {
		return nil, err
	}
	return &Plan{
		language: req.Language, targetType: req.TargetType, env: env, archive: archive, wasm: wasm,
		argv: argv, announce: "Compiling " + req.TargetType + " (rust)...",
	}, nil
}

// packed is the sources' archive, or the refusal of one that cannot be.
func packed(sources map[string][]byte) ([]byte, error) {
	archive, err := pack(sources)
	if f, ok := err.(*packFailed); ok {
		return nil, malformed(f.path + " cannot be a file of the build's source archive")
	}
	if err != nil {
		return nil, malformed("the sources do not make a source archive")
	}
	return archive, nil
}

// crate is the first `name = "…"` at a line's start of a manifest, as
// Locus.Builder reads it with PCRE: \s there is ASCII's six, vertical tab
// among them, which RE2's \s is not, so the class is written out.
var crate = regexp.MustCompile(`(?m)^[\t\n\v\f\r ]*name[\t\n\v\f\r ]*=[\t\n\v\f\r ]*"([^"]+)"`)

// crateName is what Cargo names the WASM after: the crate, with hyphens
// as underscores, cyfr_reagent where the manifest names none.
func crateName(manifest string) string {
	m := crate.FindStringSubmatch(manifest)
	if m == nil {
		return "cyfr_reagent"
	}
	return strings.ReplaceAll(m[1], "-", "_")
}

// witFiles are the WIT files of cyfr:host a reagent compiles against, the
// host's ABI, as this binary was made with them, at wit/deps/cyfr-host/:
// none where the sources carry that folder themselves. The crate's own
// world and any other folder of its wit/ are its own.
func witFiles(sources map[string][]byte) ([]Source, error) {
	for path := range sources {
		if strings.HasPrefix(path, "wit/deps/cyfr-host/") {
			return nil, nil
		}
	}
	if len(wit) == 0 {
		return nil, unavailable("this release embeds no WIT for a reagent")
	}
	return wit, nil
}

// cargoSeed is the Cargo seed a Rust build copies its registry from: ""
// for none, or a configured one whose registry is there. A seed that is
// configured and absent is a broken image.
func cargoSeed(seed string) (string, error) {
	if seed == "" {
		return "", nil
	}
	registry := strings.TrimRight(seed, "/") + "/registry"
	if info, err := os.Stat(registry); err != nil || !info.IsDir() {
		return "", unavailable("the Cargo seed " + registry + " is missing from this image")
	}
	return seed, nil
}

// ————— the output archive, as it arrives —————

// wireless says an output's path is one the wire does not carry.
const wireless = "the build's output names a path the wire does not carry"

// refusedOutput is an output the builder refuses: why, said at its stage,
// and then the build answered failed with status 0. The command believed
// it succeeded; what it left is not an output this builder answers, and
// the line is the only evidence of why.
type refusedOutput struct {
	stage   string
	message string
}

func (r *refusedOutput) Error() string { return "builds: the build's output is refused" }

// outputs is the output archive's reader and what was sent of it: the
// file being sent, if it is an output, every output begun by its path as
// PathSafety reads it, every file sent with its size and digest, the
// lines sent, the bytes, and the entries skipped.
type outputs struct {
	plan    *Plan
	archive *archiveReader
	started bool
	file    *sending
	named   map[string]bool
	sent    []builderprotocol.Output
	seq     uint64
	bytes   uint64
	skipped int
}

// sending is an output file whose bytes are leaving.
type sending struct {
	path string
	size uint64
	hash hash.Hash
}

func newOutputs(plan *Plan) *outputs {
	return &outputs{plan: plan, archive: newArchiveReader(builderprotocol.MaxOutputFiles), named: map[string]bool{}}
}

// take reads the next piece of the archive. Each stage it enters is said
// (say) and each output line handed on (hand), the next only once the
// last returned; an error of either ends the stream and is answered as it
// is. An archive the builder refuses is a *refusedOutput.
func (o *outputs) take(piece []byte, say func(stage, message string) error, hand func(line []byte) error) error {
	events, refusal := o.archive.read(piece)
	if refusal != nil {
		return &refusedOutput{stage: "compiling", message: refusalSentence(refusal)}
	}
	for _, e := range events {
		// The archive begins once the build is done compiling: a
		// reagent's stage is said then.
		if !o.started {
			o.started = true
			if o.plan.language == "rust" {
				if err := say("validating", "Validating WASM binary..."); err != nil {
					return err
				}
			}
		}
		if err := o.event(e, hand); err != nil {
			return err
		}
	}
	return nil
}

func (o *outputs) event(e archiveEvent, hand func(line []byte) error) error {
	switch e.kind {
	case eventFile:
		path, ok := o.outputPath(e.name)
		if !ok {
			o.file = nil
			return nil
		}
		total := o.bytes + e.size
		if total > builderprotocol.MaxOutputBytes {
			return &refusedOutput{stage: "validating", message: "the build's outputs total " +
				strconv.FormatUint(total, 10) + " bytes; at most " + strconv.Itoa(builderprotocol.MaxOutputBytes) + " are answered"}
		}
		// A path the wire does not carry is refused at its header, so a
		// file of no bytes, which no output line carries, is refused as
		// one of some: the result could not name it.
		if builderprotocol.OutputPath(path) != nil {
			return &refusedOutput{stage: "compiling", message: wireless}
		}
		// A file named again, in its spelling or another PathSafety reads
		// as the same (a/b and a//b), is refused before any of its bytes
		// leave: its result could name only one of them.
		named := canonical(path)
		if o.named[named] {
			return &refusedOutput{stage: "compiling", message: "the build's output names a path twice"}
		}
		o.named[named] = true
		o.file = &sending{path: path, hash: sha256.New()}
	case eventData:
		if o.file != nil {
			return o.send(e.data, hand)
		}
	case eventFileEnd:
		if o.file != nil {
			o.sent = append(o.sent, builderprotocol.Output{Path: o.file.path, Size: o.file.size,
				Digest: "sha256:" + hex.EncodeToString(o.file.hash.Sum(nil))})
			o.file = nil
		}
	case eventSkipped:
		o.skipped++
	}
	return nil
}

// send hands one piece of the file being sent as its output line.
func (o *outputs) send(chunk []byte, hand func(line []byte) error) error {
	seq := o.seq + 1
	line, err := builderprotocol.EncodeOutput(o.file.path, seq, chunk)
	if err != nil {
		// The path was held to the wire's rule at its header, so this is
		// no line of the wire's.
		return &refusedOutput{stage: "compiling", message: wireless}
	}
	if err := hand(line); err != nil {
		return err
	}
	o.file.size += uint64(len(chunk))
	o.file.hash.Write(chunk)
	o.seq = seq
	o.bytes += uint64(len(chunk))
	return nil
}

// outputPath is the path an archive entry is sent under: a reagent's
// WASM, its lockfile and its crate's WIT files under wit/, a tincture's
// dist/ files; false for any other entry.
func (o *outputs) outputPath(name string) (string, bool) {
	if o.plan.language == "rust" {
		switch {
		case name == o.plan.wasm:
			return builderprotocol.ReagentWasm, true
		case name == "Cargo.lock":
			return builderprotocol.ReagentLockfile, true
		case strings.HasPrefix(name, builderprotocol.ReagentWit+"/") && builderprotocol.ReagentOutput(name):
			return name, true
		}
		return "", false
	}
	if rel, ok := strings.CutPrefix(name, "dist/"); ok && rel != "" {
		return rel, true
	}
	return "", false
}

// end answers the outputs, in the order the archive held them, once the
// build's standard output has ended: the archive must have ended whole, a
// reagent must have its WASM and a tincture's dist/ must hold a file.
func (o *outputs) end() ([]builderprotocol.Output, error) {
	if !o.archive.ended() {
		return nil, &refusedOutput{stage: "compiling", message: refusalSentence(&archiveRefusal{kind: unreadable})}
	}
	if o.plan.language == "rust" {
		for _, s := range o.sent {
			if s.Path == builderprotocol.ReagentWasm {
				return o.sent, nil
			}
		}
		return nil, &refusedOutput{stage: "compiling", message: "cargo exited 0 without producing " + o.plan.wasm}
	}
	if len(o.sent) == 0 {
		return nil, &refusedOutput{stage: "compiling", message: "the build produced no output files in dist/"}
	}
	return o.sent, nil
}

// refusalSentence is why an output archive was refused, as the progress
// line says it.
func refusalSentence(r *archiveRefusal) string {
	switch r.kind {
	case tooManyFiles:
		return "the build produced more than " + strconv.Itoa(r.max) + " files"
	case unsafePath:
		return "the build's output names an unsafe path"
	}
	return "the build's output archive is unreadable"
}

// canonical is a path as PathSafety reads it: its segments, the empty ones
// dropped, joined by single slashes.
func canonical(path string) string {
	segments := strings.Split(path, "/")
	kept := segments[:0]
	for _, s := range segments {
		if s != "" {
			kept = append(kept, s)
		}
	}
	return strings.Join(kept, "/")
}
