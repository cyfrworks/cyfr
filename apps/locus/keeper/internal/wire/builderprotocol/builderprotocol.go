// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package builderprotocol is the builds service's side of
// Prima.BuilderProtocol, the wire between CYFR's build client and the
// builds role: the header's check, the request and the
// health request read, every answer line written, and the refusals with
// their statuses and sentences. Prima's module is the one definition;
// contracts/vectors/locus_builds.json holds this package to it. Signing a
// request is CYFR's and reading the answer's lines is the client's: neither
// is here.
//
// A request's header names the home it is of by that home's own id, and is
// signed under the key the builds role is given of that home
// (locushomes.RoleKey), its request key: whose it is, is read first (HomeOf),
// and then held to that home's key (VerifyHeader). Its body names an athanor as
// that home knows it.
//
// A body is read as Prima reads it (wirejson): the version first, only
// the integer Version; then exactly the shape's members, an unknown one
// before a missing one, the unknown one named the lesser in byte order
// and the missing one in the shape's order; then each member in the
// shape's order. A request's sources are read in two passes: every
// entry's members, path and name first, and the encoded bound, before any
// of them is decoded; its libraries, the one member a reagent's request
// may leave out and a tincture's never names, after them, each whole
// before the next. A line is written only when Prima's encoder would
// write it, and as its bytes.
//
// Nothing a request carries reaches an error's text but through
// ReadError.Sentence, the sentence the wire answers with, which quotes
// the member or path it names, and Bounded cuts it to the wire's bound.
package builderprotocol

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"maps"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/pathsafety"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

const (
	// Version is the protocol every body carries.
	Version = 4
	// Service is the service's name within the MAC domain.
	Service = "builds"
	// WindowMs is how far a header's ts may be from the verifier's clock,
	// either side; at WindowMs it verifies.
	WindowMs = 30_000
	// BuildRoute and HealthRoute are the two operations' routes.
	BuildRoute  = "/locus/v1/builds/build"
	HealthRoute = "/locus/v1/builds/health"

	// MaxSourceBytes bounds a request's inputs: its sources' bytes, and
	// with them its libraries' bytes and their WIT's.
	MaxSourceBytes = 1_048_576
	MaxSourceFiles = 512
	// MaxLibraries is the most libraries a request names
	// (Prima.Manifest.Embeds.max/0), and MaxLibraryWitFiles the most WIT
	// files one of them carries.
	MaxLibraries       = 2
	MaxLibraryWitFiles = 64
	MaxRequestBytes    = 2_000_000
	MaxOutputBytes     = 64 * 1_048_576
	MaxOutputFiles     = 500
	MaxOutputPathBytes = 1024
	MaxOutputLineBytes = 1_048_576
	// MaxChunkBytes is the most bytes one output line's chunk carries: the
	// largest whose base64 fits an output line at its longest (Prima's
	// max_chunk_bytes/0, derived there from the encoder).
	MaxChunkBytes = 784_845
	// MaxResultLineBytes is the most bytes a result line spans with its
	// newline (Prima's max_result_line_bytes/0).
	MaxResultLineBytes = 1_079_592
	MaxLineSize        = 1_079_592
	// MaxLineBytes is the most bytes one progress message or refusal
	// sentence holds.
	MaxLineBytes = 65_536
	MaxLogBytes  = 2_000_000

	// ReagentWasm and ReagentLockfile are the paths of a reagent build's
	// WASM and lockfile among its outputs, and ReagentWit the folder its
	// crate's WIT files leave under, as it was built against them.
	ReagentWasm     = "reagent.wasm"
	ReagentLockfile = "Cargo.lock"
	ReagentWit      = "wit"

	// maxSeq is the largest seq an answer reaches, one line a byte.
	maxSeq = MaxOutputBytes
	// maxText is the most bytes a toolchain's text or a signal holds.
	maxText = 256
)

// Label is the label a home's request key derives over and its signature's
// prefix (macenvelope.Label of Service).
const Label = macenvelope.Domain + "/" + Service

// languages are the toolchain languages, in Prima's order; languageFor
// pairs each build target, a reagent or a tincture, with the language it
// is built from; stages are the stages a progress line names.
var (
	languages   = []string{"rust", "javascript"}
	languageFor = map[string]string{"reagent": "rust", "tincture": "javascript"}
	stages      = []string{"preparing", "compiling", "validating", "output"}
)

// statuses are the HTTP status a refusal made before the stream began is
// answered at, by its class.
var statuses = map[string]int{
	"malformed":         400,
	"unauthorized":      401,
	"protocol_mismatch": 409,
	"failed":            422,
	"capacity":          429,
	"unavailable":       503,
	"no_memory":         423,
	"timeout":           504,
	"memory":            507,
}

var unauthorizedReasons = []string{"unknown_version", "malformed", "outside_window", UnknownHome, "bad_mac", "replayed"}

// UnknownHome is the reason a request of a home that is not known here is
// refused for.
const UnknownHome = "unknown_home"

// ————— authentication —————

// request is the signature a build request's header carries.
var request = macenvelope.Envelope{
	Prefix: Label,
	Kind:   "request",
	Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String}},
}

// Auth is a verified header's fields: the home the request is of, its instant
// and its nonce.
type Auth struct {
	Home  string
	Ts    uint64
	Nonce string
}

// readHeader reads a request's header at now, and answers what it says, which
// nobody vouches for, or the reason of one that is no request's whatever the
// key.
func readHeader(header string, now int64) (macenvelope.Parsed, string) {
	p, err := request.ReadAt(header, now, WindowMs)
	switch {
	case err == macenvelope.ErrUnknownVersion:
		return macenvelope.Parsed{}, "unknown_version"
	case err == macenvelope.ErrOutsideWindow:
		return macenvelope.Parsed{}, "outside_window"
	case err != nil || !locusstream.HomeID(p.Message["home"].(string)):
		return macenvelope.Parsed{}, "malformed"
	}
	return p, ""
}

// HomeOf is the home a request's x-cyfr-auth header says it is of at now (Unix
// ms), which nothing vouches for before VerifyHeader does with that home's key,
// or VerifyHeader's reason of a header that is no request's whatever the key.
func HomeOf(header string, now int64) (home, reason string) {
	p, reason := readHeader(header, now)
	if reason != "" {
		return "", reason
	}
	return p.Message["home"].(string), ""
}

// VerifyHeader verifies a request's x-cyfr-auth header under its home's
// request key at now (Unix ms), before the body is read: its fields and the
// body hash it names, or the reason it is refused, in Prima's order,
// "unknown_version" (a version token other than v1), "malformed" (a home that
// is no home's id among it), "outside_window", "bad_mac". The zero Key verifies
// nothing.
func VerifyHeader(requestKey macenvelope.Key, header string, now int64) (Auth, string, string) {
	p, reason := readHeader(header, now)
	if reason != "" {
		return Auth{}, "", reason
	}
	if !request.VerifyHeader(requestKey, p.Message, p.BodyHash, p.MAC) {
		return Auth{}, "", "bad_mac"
	}
	m := p.Message
	return Auth{Home: m["home"].(string), Ts: m["ts"].(uint64), Nonce: m["nonce"].(string)}, p.BodyHash, ""
}

// VerifyBody is whether body is the one a verified header named; another
// is refused bad_mac.
func VerifyBody(bodyHash string, body []byte) bool {
	return macenvelope.VerifyBody(bodyHash, body)
}

// ————— reading —————

// ReadError is why a body does not read, or why a line is not written:
// Prima's read_error, by its Kind.
//   - "not_json", "version" (Client the version presented when it is a
//     positive integer, its decimal text; "" otherwise);
//   - "unknown_field", "missing_field", "invalid_field": Name the member,
//     by its path ("sources[2].path");
//   - "unpaired": Language and TargetType;
//   - "too_large" (What "request", "sources", "inputs", "outputs",
//     "chunk" or "line") and "too_many" (What "sources", "libraries",
//     "wit" or "outputs"): Bytes, the size or count seen, and Max;
//   - "duplicate_path", "unsafe_path", "empty_chunk": Name the path;
//   - "digest_mismatch": Name the library ("libraries[0]").
type ReadError struct {
	Kind       string
	Name       string
	Language   string
	TargetType string
	What       string
	Bytes, Max int64
	Client     string
}

// Sentence is why the body did not read, for the other end
// (Prima.BuilderProtocol.describe/1). A version is answered as
// protocol_mismatch and has none.
func (e *ReadError) Sentence() string {
	n := strconv.FormatInt
	switch e.Kind {
	case "not_json":
		return "the body is not a JSON object"
	case "unknown_field":
		return e.Name + " is not a field of this message"
	case "missing_field":
		return e.Name + " is required"
	case "invalid_field":
		return e.Name + " is not of the form this message takes"
	case "unpaired":
		return "a " + e.TargetType + " is not built from " + e.Language
	case "too_large":
		switch e.What {
		case "request":
			return "the request is " + n(e.Bytes, 10) + " bytes; at most " + n(e.Max, 10) + " are read"
		case "line":
			return "a line is " + n(e.Bytes, 10) + " bytes; at most " + n(e.Max, 10) + " are read"
		case "inputs":
			return "the sources and libraries total " + n(e.Bytes, 10) + " bytes; at most " + n(e.Max, 10) + " are read"
		}
		return e.What + " total " + n(e.Bytes, 10) + " bytes; at most " + n(e.Max, 10) + " are read"
	case "too_many":
		if e.What == "libraries" {
			return "libraries name " + n(e.Bytes, 10) + "; at most " + n(e.Max, 10) + " are read"
		}
		return e.What + " name " + n(e.Bytes, 10) + " files; at most " + n(e.Max, 10) + " are read"
	case "duplicate_path":
		return e.Name + " is named twice"
	case "unsafe_path":
		return e.Name + " is not a safe relative path"
	case "empty_chunk":
		return "an output line of " + e.Name + " carries no bytes"
	case "digest_mismatch":
		return "the digest of " + e.Name + " is not its bytes'"
	}
	return ""
}

// Refusal is the refusal a body that does not read is answered with
// (Prima.BuilderProtocol.refusal_for/1): protocol_mismatch naming both
// versions for one at another version, malformed with Sentence for any
// other. Bounded then cuts the sentence to the wire's bound.
func (e *ReadError) Refusal() Refusal {
	if e.Kind == "version" {
		return ProtocolMismatch(e.Client)
	}
	return Malformed(e.Sentence())
}

func field(kind, name string) *ReadError { return &ReadError{Kind: kind, Name: name} }

// AdmitRequestBytes is nil when a body of n bytes may be read at all,
// before any of it is.
func AdmitRequestBytes(n int64) *ReadError {
	if n > MaxRequestBytes {
		return &ReadError{Kind: "too_large", What: "request", Bytes: n, Max: MaxRequestBytes}
	}
	return nil
}

// Source is one file of a request: its path and its decoded bytes.
type Source struct {
	Path  string
	Bytes []byte
}

// Library is a library the reagent a request builds embeds: its pinned
// reagent reference, the digest of its bytes, the bytes, and the WIT files
// of its own package in the body's order, each a .wit file at the top of
// its package's folder (witName).
type Library struct {
	Reference string
	Digest    string
	Wasm      []byte
	Wit       []Source
}

// Request is a build request as the builder reads it. Deadline is the
// instant, in Unix ms, by which the build must have finished: a
// non-negative integer of any size, as its decimal digits, none
// truncated. Sources are in the body's order, each path named once, and
// Libraries in the body's order, none where the body names none.
type Request struct {
	AthanorID  string
	Language   string
	TargetType string
	Resolve    bool
	Deadline   string
	Sources    []Source
	Libraries  []Library
}

// requestFields are a request's members but libraries, which a reagent's
// request may leave out and a tincture's has not: a tincture embeds no
// library.
var requestFields = []string{"version", "athanor_id", "language", "target_type", "resolve", "deadline", "sources"}

// ReadRequest reads a build request's body strictly: its size, then
// every member and bound, in Prima's order.
func ReadRequest(body []byte) (Request, *ReadError) {
	wire, err := object(body)
	if err != nil {
		return Request{}, err
	}
	members := maps.Clone(wire)
	if wire["target_type"] != "tincture" {
		delete(members, "libraries")
	}
	if err := exact(members, requestFields, ""); err != nil {
		return Request{}, err
	}
	var r Request
	id, ok := wire["athanor_id"].(string)
	if !ok || !locuspool.AthanorID(id) {
		return Request{}, field("invalid_field", "athanor_id")
	}
	r.AthanorID = id
	if r.Language, r.TargetType, err = pairing(wire); err != nil {
		return Request{}, err
	}
	if r.Resolve, ok = wire["resolve"].(bool); !ok {
		return Request{}, field("invalid_field", "resolve")
	}
	if r.Deadline, ok = whole(wire["deadline"]); !ok {
		return Request{}, field("invalid_field", "deadline")
	}
	if r.Sources, err = sources(wire["sources"]); err != nil {
		return Request{}, err
	}
	total := int64(0)
	for _, s := range r.Sources {
		total += int64(len(s.Bytes))
	}
	if list, named := wire["libraries"]; named {
		if r.Libraries, err = libraries(list, total); err != nil {
			return Request{}, err
		}
	}
	return r, nil
}

// ReadHealthRequest reads a health request's body strictly.
func ReadHealthRequest(body []byte) *ReadError {
	wire, err := object(body)
	if err != nil {
		return err
	}
	return exact(wire, []string{"version"}, "")
}

// object is body read as a JSON object at Version, its size admitted
// first.
func object(body []byte) (map[string]any, *ReadError) {
	if err := AdmitRequestBytes(int64(len(body))); err != nil {
		return nil, err
	}
	wire, err := wirejson.Object(body)
	if err != nil {
		return nil, &ReadError{Kind: "not_json"}
	}
	if v, ok := wire["version"].(wirejson.Number); !ok || v != wirejson.Number(strconv.Itoa(Version)) {
		e := &ReadError{Kind: "version"}
		if ok && v.Integer() && !strings.HasPrefix(string(v), "-") && v != "0" {
			e.Client = string(v)
		}
		return nil, e
	}
	return wire, nil
}

// whole is v's decimal digits when it is a non-negative integer of any
// size: Prima's reader reads -0 as 0.
func whole(v any) (string, bool) {
	n, ok := v.(wirejson.Number)
	if !ok || !n.Integer() {
		return "", false
	}
	if n == "-0" {
		return "0", true
	}
	if strings.HasPrefix(string(n), "-") {
		return "", false
	}
	return string(n), true
}

// exact refuses a member names lacks, the lesser in byte order, before a
// member of names that wire lacks, the first in names' order. Prima names
// the lesser of an object of at most 32 members, and one of its own past
// that; this names the lesser at every size.
func exact(wire map[string]any, names []string, at string) *ReadError {
	var unknown []string
	for name := range wire {
		if !slices.Contains(names, name) {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return field("unknown_field", at+unknown[0])
	}
	for _, name := range names {
		if _, ok := wire[name]; !ok {
			return field("missing_field", at+name)
		}
	}
	return nil
}

func roster(wire map[string]any, name string, values []string) (string, *ReadError) {
	v, ok := wire[name].(string)
	if !ok || !slices.Contains(values, v) {
		return "", field("invalid_field", name)
	}
	return v, nil
}

func targetTypes() []string {
	types := make([]string, 0, len(languageFor))
	for t := range languageFor {
		types = append(types, t)
	}
	return types
}

// pairing is the language and the type, each of its roster, and paired.
func pairing(wire map[string]any) (string, string, *ReadError) {
	language, err := roster(wire, "language", languages)
	if err != nil {
		return "", "", err
	}
	target, err := roster(wire, "target_type", targetTypes())
	if err != nil {
		return "", "", err
	}
	if languageFor[target] != language {
		return "", "", &ReadError{Kind: "unpaired", Language: language, TargetType: target}
	}
	return language, target, nil
}

// sources reads the list in two passes: every entry's members, path and
// name, and the encoded bound, before any entry is decoded, then the
// bytes, held to the decoded bound as they are.
func sources(v any) ([]Source, *ReadError) {
	list, ok := v.([]any)
	if !ok || len(list) == 0 {
		return nil, field("invalid_field", "sources")
	}
	if len(list) > MaxSourceFiles {
		return nil, &ReadError{Kind: "too_many", What: "sources", Bytes: int64(len(list)), Max: MaxSourceFiles}
	}
	seen := map[string]bool{}
	encoded := int64(0)
	for i, item := range list {
		at := "sources[" + strconv.Itoa(i) + "]"
		entry, ok := item.(map[string]any)
		if !ok {
			return nil, field("invalid_field", at)
		}
		if err := exact(entry, []string{"path", "base64"}, at+"."); err != nil {
			return nil, err
		}
		path, err := safePath(entry["path"], at+".")
		if err != nil {
			return nil, err
		}
		if seen[path] {
			return nil, field("duplicate_path", path)
		}
		seen[path] = true
		text, ok := entry["base64"].(string)
		if !ok {
			return nil, field("invalid_field", at+".base64")
		}
		encoded += int64(len(text))
	}
	// Base64 spells n bytes in at most 4n/3 + 4 characters, so a list
	// whose encoded total passes this cannot decode within the bound.
	if encoded > MaxSourceBytes*4/3+4*MaxSourceFiles {
		return nil, &ReadError{Kind: "too_large", What: "sources", Bytes: encoded * 3 / 4, Max: MaxSourceBytes}
	}
	out := make([]Source, 0, len(list))
	total := int64(0)
	for i, item := range list {
		entry := item.(map[string]any)
		b, ok := macenvelope.DecodeStd(entry["base64"].(string))
		if !ok {
			return nil, field("invalid_field", "sources["+strconv.Itoa(i)+"].base64")
		}
		if total += int64(len(b)); total > MaxSourceBytes {
			return nil, &ReadError{Kind: "too_large", What: "sources", Bytes: total, Max: MaxSourceBytes}
		}
		out = append(out, Source{Path: entry["path"].(string), Bytes: b})
	}
	return out, nil
}

// libraries reads a request's libraries after its sources, whose decoded
// bytes are total: 1 to MaxLibraries of them, each whole before the next,
// its reference and digest named by no library before it, its bytes and
// its WIT counted with total against MaxSourceBytes.
func libraries(v any, total int64) ([]Library, *ReadError) {
	list, ok := v.([]any)
	if !ok || len(list) == 0 {
		return nil, field("invalid_field", "libraries")
	}
	if len(list) > MaxLibraries {
		return nil, &ReadError{Kind: "too_many", What: "libraries", Bytes: int64(len(list)), Max: MaxLibraries}
	}
	read := make([]Library, 0, len(list))
	for i, item := range list {
		l, err := library(item, "libraries["+strconv.Itoa(i)+"]", read, &total)
		if err != nil {
			return nil, err
		}
		read = append(read, l)
	}
	return read, nil
}

// library reads one library as Prima reads it, adding its bytes and its
// WIT's to total. Its bytes' text is named name.base64, as Prima names it.
func library(item any, name string, read []Library, total *int64) (Library, *ReadError) {
	entry, ok := item.(map[string]any)
	if !ok {
		return Library{}, field("invalid_field", name)
	}
	at := name + "."
	if err := exact(entry, []string{"reference", "digest", "wasm", "wit"}, at); err != nil {
		return Library{}, err
	}
	reference, ok := entry["reference"].(string)
	if !ok || !pinnedReagent(reference) || slices.ContainsFunc(read, func(l Library) bool { return l.Reference == reference }) {
		return Library{}, field("invalid_field", at+"reference")
	}
	sum, ok := entry["digest"].(string)
	if !ok || !digest.MatchString(sum) || slices.ContainsFunc(read, func(l Library) bool { return l.Digest == sum }) {
		return Library{}, field("invalid_field", at+"digest")
	}
	text, ok := entry["wasm"].(string)
	if !ok {
		return Library{}, field("invalid_field", at+"wasm")
	}
	// The body's own bound already holds what is decoded here.
	wasm, ok := macenvelope.DecodeStd(text)
	if !ok {
		return Library{}, field("invalid_field", at+"base64")
	}
	if *total += int64(len(wasm)); *total > MaxSourceBytes {
		return Library{}, &ReadError{Kind: "too_large", What: "inputs", Bytes: *total, Max: MaxSourceBytes}
	}
	if h := sha256.Sum256(wasm); "sha256:"+hex.EncodeToString(h[:]) != sum {
		return Library{}, field("digest_mismatch", name)
	}
	wit, err := libraryWit(entry["wit"], at+"wit", total)
	if err != nil {
		return Library{}, err
	}
	return Library{Reference: reference, Digest: sum, Wasm: wasm, Wit: wit}, nil
}

// witName is whether a library's WIT file's path, one safePath admits,
// is registration's WIT file (Prima.ReagentFeatures.wit_path?/1: a safe
// relative path ending .wit) in one segment, a file at the top of its
// package's folder.
func witName(path string) bool {
	return strings.HasSuffix(path, ".wit") && !strings.Contains(path, "/")
}

// libraryWit reads a library's WIT files as the sources' shapes are read,
// 1 to MaxLibraryWitFiles entries, every entry's members, path and name;
// then every path held to witName; then each decoded against what is left
// of the bound, adding to total.
func libraryWit(v any, name string, total *int64) ([]Source, *ReadError) {
	list, ok := v.([]any)
	if !ok || len(list) == 0 {
		return nil, field("invalid_field", name)
	}
	if len(list) > MaxLibraryWitFiles {
		return nil, &ReadError{Kind: "too_many", What: "wit", Bytes: int64(len(list)), Max: MaxLibraryWitFiles}
	}
	seen := map[string]bool{}
	for i, item := range list {
		at := name + "[" + strconv.Itoa(i) + "]"
		entry, ok := item.(map[string]any)
		if !ok {
			return nil, field("invalid_field", at)
		}
		if err := exact(entry, []string{"path", "base64"}, at+"."); err != nil {
			return nil, err
		}
		path, err := safePath(entry["path"], at+".")
		if err != nil {
			return nil, err
		}
		if seen[path] {
			return nil, field("duplicate_path", path)
		}
		seen[path] = true
		if _, ok := entry["base64"].(string); !ok {
			return nil, field("invalid_field", at+".base64")
		}
	}
	for i, item := range list {
		if !witName(item.(map[string]any)["path"].(string)) {
			return nil, field("invalid_field", name+"["+strconv.Itoa(i)+"].path")
		}
	}
	out := make([]Source, 0, len(list))
	for i, item := range list {
		entry := item.(map[string]any)
		b, ok := macenvelope.DecodeStd(entry["base64"].(string))
		if !ok {
			return nil, field("invalid_field", name+"["+strconv.Itoa(i)+"].base64")
		}
		if *total += int64(len(b)); *total > MaxSourceBytes {
			return nil, &ReadError{Kind: "too_large", What: "inputs", Bytes: *total, Max: MaxSourceBytes}
		}
		out = append(out, Source{Path: entry["path"].(string), Bytes: b})
	}
	return out, nil
}

// semver is a reference's version, strict semver as Prima.EntryRef reads
// it.
var semver = regexp.MustCompile(`\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(\.(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?(\+[0-9a-zA-Z-]+(\.[0-9a-zA-Z-]+)*)?\z`)

// pinnedReagent is whether ref is a reagent's reference at its version as
// Prima.EntryRef parses it and spells it back the same: the kind r, a
// version after the last colon in strict semver, and before it a
// namespace and a name split at the last dot, neither empty. What Prima's
// parse trims is whitespace at an end, where such a reference has none.
func pinnedReagent(ref string) bool {
	rest, ok := strings.CutPrefix(ref, "r:")
	i := strings.LastIndex(rest, ":")
	if !ok || i < 0 || !semver.MatchString(rest[i+1:]) {
		return false
	}
	dot := strings.LastIndex(rest[:i], ".")
	return dot > 0 && dot < i-1
}

// safePath is a path that is text, not empty and safe (pathsafety), named
// in its refusal; one that is not text is the member's.
func safePath(v any, at string) (string, *ReadError) {
	path, ok := v.(string)
	if !ok {
		return "", field("invalid_field", at+"path")
	}
	if path == "" || pathsafety.RelativePath(path) != "" {
		return "", field("unsafe_path", path)
	}
	return path, nil
}

// outputPath refuses an output's path past MaxOutputPathBytes or holding
// a control character (C0 or DEL), each of which a line's bound counts at
// most twice once escaped, or one that is no UTF-8, which no line spells.
func outputPath(path, at string) *ReadError {
	if len(path) > MaxOutputPathBytes || !utf8.ValidString(path) || strings.ContainsFunc(path, func(r rune) bool { return r < 0x20 || r == 0x7f }) {
		return field("invalid_field", at+"path")
	}
	return nil
}

// ————— writing —————

func line(members map[string]any) []byte {
	members["version"] = Version
	b, err := wirejson.Write(members)
	if err != nil {
		// Every member was checked as Prima checks it before it is written.
		panic("builderprotocol: an unwritable line: " + err.Error())
	}
	return b
}

// EncodeProgress is one progress line of a build's answer, without its
// newline: stage one of stages, message UTF-8 of at most MaxLineBytes.
func EncodeProgress(stage, message string) ([]byte, *ReadError) {
	if !slices.Contains(stages, stage) {
		return nil, field("invalid_field", "stage")
	}
	if len(message) > MaxLineBytes {
		return nil, &ReadError{Kind: "too_large", What: "line", Bytes: int64(len(message)), Max: MaxLineBytes}
	}
	if !utf8.ValidString(message) {
		return nil, field("invalid_field", "message")
	}
	return line(map[string]any{"type": "progress", "stage": stage, "message": message}), nil
}

// OutputPath refuses a path no output line and no result carries: past
// MaxOutputPathBytes, holding a control character, no UTF-8, empty or
// unsafe (pathsafety). It is EncodeOutput's and EncodeResult's rule for an
// output's path, which the builder applies at a file's header, so a file
// of no bytes, which no output line carries, is held to it too.
func OutputPath(path string) *ReadError {
	if err := outputPath(path, ""); err != nil {
		return err
	}
	_, err := safePath(path, "")
	return err
}

// ReagentOutput is whether path may be among a reagent build's outputs
// (Prima.BuilderProtocol.reagent_output?/1): its WASM, its lockfile, or a
// WIT file under ReagentWit, a path that begins wit/ and ends .wit.
func ReagentOutput(path string) bool {
	return path == ReagentWasm || path == ReagentLockfile ||
		strings.HasPrefix(path, ReagentWit+"/") && strings.HasSuffix(path, ".wit")
}

// EncodeOutput is the seq'th output line of an answer, a chunk of the
// file at path of 1 to MaxChunkBytes bytes, without its newline.
func EncodeOutput(path string, seq uint64, chunk []byte) ([]byte, *ReadError) {
	if err := OutputPath(path); err != nil {
		return nil, err
	}
	if seq < 1 || seq > maxSeq {
		return nil, field("invalid_field", "seq")
	}
	if len(chunk) > MaxChunkBytes {
		return nil, &ReadError{Kind: "too_large", What: "chunk", Bytes: int64(len(chunk)), Max: MaxChunkBytes}
	}
	if len(chunk) == 0 {
		return nil, field("empty_chunk", path)
	}
	return line(map[string]any{"type": "output", "path": path, "seq": seq, "bytes": base64.StdEncoding.EncodeToString(chunk)}), nil
}

// Output is one file a result names: its path, its size and the digest
// of its bytes ("sha256:" and 64 lowercase hexadecimal digits).
type Output struct {
	Path   string
	Size   uint64
	Digest string
}

var digest = regexp.MustCompile(`\Asha256:[0-9a-f]{64}\z`)

// EncodeResult is the terminal line of a finished build, without its
// newline: its language and type paired, and 1 to MaxOutputFiles
// outputs, each path once, their sizes within MaxOutputBytes together; a
// reagent's are its WASM, at most its lockfile, and its WIT files
// (ReagentOutput).
func EncodeResult(language, targetType string, outputs []Output) ([]byte, *ReadError) {
	language, targetType, err := pairing(map[string]any{"language": language, "target_type": targetType})
	if err != nil {
		return nil, err
	}
	if len(outputs) == 0 {
		return nil, field("invalid_field", "outputs")
	}
	if len(outputs) > MaxOutputFiles {
		return nil, &ReadError{Kind: "too_many", What: "outputs", Bytes: int64(len(outputs)), Max: MaxOutputFiles}
	}
	seen := map[string]bool{}
	total := uint64(0)
	wire := make([]any, len(outputs))
	for i, o := range outputs {
		at := "outputs[" + strconv.Itoa(i) + "]."
		if err := outputPath(o.Path, at); err != nil {
			return nil, err
		}
		if _, err := safePath(o.Path, at); err != nil {
			return nil, err
		}
		if o.Size > MaxOutputBytes {
			return nil, field("invalid_field", at+"size")
		}
		if !digest.MatchString(o.Digest) {
			return nil, field("invalid_field", at+"digest")
		}
		if seen[o.Path] {
			return nil, field("duplicate_path", o.Path)
		}
		seen[o.Path] = true
		if total += o.Size; total > MaxOutputBytes {
			return nil, &ReadError{Kind: "too_large", What: "outputs", Bytes: int64(total), Max: MaxOutputBytes}
		}
		wire[i] = map[string]any{"path": o.Path, "size": o.Size, "digest": o.Digest}
	}
	if language == "rust" {
		others := 0
		for path := range seen {
			if !ReagentOutput(path) {
				others++
			}
		}
		if !seen[ReagentWasm] || others > 0 {
			return nil, field("invalid_field", "outputs")
		}
	}
	return line(map[string]any{"type": "result", "language": language, "target_type": targetType, "outputs": wire}), nil
}

// Toolchain is what one toolchain reports on a health answer.
type Toolchain struct {
	Available   bool
	Command     string
	Description string
}

// EncodeHealth is the one line of a health answer, without its newline:
// a toolchain for each of languages and no other, each text UTF-8 of 1 to
// 256 bytes.
func EncodeHealth(toolchains map[string]Toolchain) ([]byte, *ReadError) {
	named := map[string]any{}
	for language := range toolchains {
		named[language] = true
	}
	if err := exact(named, languages, "toolchains."); err != nil {
		return nil, err
	}
	wire := map[string]any{}
	for _, language := range languages {
		t := toolchains[language]
		at := "toolchains." + language + "."
		for _, f := range []struct{ name, text string }{{"command", t.Command}, {"description", t.Description}} {
			if !text(f.text) {
				return nil, field("invalid_field", at+f.name)
			}
		}
		wire[language] = map[string]any{"available": t.Available, "command": t.Command, "description": t.Description}
	}
	return line(map[string]any{"type": "health", "toolchains": wire}), nil
}

func text(s string) bool { return s != "" && len(s) <= maxText && utf8.ValidString(s) }

// ————— refusals —————

// Refusal is a refusal by its class, with its reason as the wire carries
// it. The constructors make each class's reason; EncodeRefusal writes one
// only when its reason is of its class's shape.
type Refusal struct {
	class  string
	reason any
}

// Class is the refusal's class; the zero Refusal has none, and
// EncodeRefusal writes no line of it.
func (r Refusal) Class() string { return r.class }

// Malformed is a body that does not read, and why, a sentence.
func Malformed(sentence string) Refusal { return Refusal{"malformed", sentence} }

// Unauthorized is a header that does not verify, one of a home that is not
// known here, or a nonce seen: one of unknown_version, malformed,
// outside_window, unknown_home, bad_mac, replayed.
func Unauthorized(reason string) Refusal { return Refusal{"unauthorized", reason} }

// Capacity is every slot of the cap, max, taken.
func Capacity(max uint64) Refusal { return Refusal{"capacity", map[string]any{"max": max}} }

// Timeout is a build past its budget.
func Timeout(budgetMs uint64) Refusal {
	return Refusal{"timeout", map[string]any{"budget_ms": budgetMs}}
}

// MemoryAt is a build ended at its memory bound.
func MemoryAt(limitBytes uint64) Refusal {
	return Refusal{"memory", map[string]any{"limit_bytes": limitBytes}}
}

// MemoryBy is a build ended for memory by cause, machine or either.
func MemoryBy(cause string) Refusal { return Refusal{"memory", map[string]any{"cause": cause}} }

// NoMemory is the keeper's refusal of the build's place for room, its
// held as the keeper gave it; EncodeRefusal writes it only when the held is
// one Prima.LocusPool.read_held/1 reads (protocol.Held.Valid).
func NoMemory(held protocol.Held) Refusal { return Refusal{"no_memory", held} }

// Unavailable is what the builder lacks to build, a sentence.
func Unavailable(sentence string) Refusal { return Refusal{"unavailable", sentence} }

// FailedStatus is a build that exited with status.
func FailedStatus(status int64) Refusal {
	return Refusal{"failed", map[string]any{"status": status}}
}

// FailedSignal is a build killed by signal.
func FailedSignal(signal string) Refusal {
	return Refusal{"failed", map[string]any{"signal": signal}}
}

// ProtocolMismatch names this end's Version and the client's, its decimal
// text, or "" for none the client named.
func ProtocolMismatch(client string) Refusal {
	reason := map[string]any{"builder": Version, "client": nil}
	if client != "" {
		reason["client"] = wirejson.Number(client)
	}
	return Refusal{"protocol_mismatch", reason}
}

// Status is the HTTP status the refusal is answered at before the stream
// began.
func (r Refusal) Status() int { return statuses[r.class] }

// Bounded is r with a malformed or unavailable sentence cut to the wire's
// bound (Sentence): a sentence may quote what the request named.
func Bounded(r Refusal) Refusal {
	if s, ok := r.reason.(string); ok && (r.class == "malformed" || r.class == "unavailable") {
		return Refusal{r.class, Sentence(s)}
	}
	return r
}

// EncodeRefusal is the one line of a refusal, without its newline, when
// its reason is of its class's shape (Prima's reason/2), and
// invalid_field "reason" otherwise.
func EncodeRefusal(r Refusal) ([]byte, *ReadError) {
	if _, ok := statuses[r.class]; !ok {
		return nil, field("invalid_field", "class")
	}
	if !reasonOf(r) {
		return nil, field("invalid_field", "reason")
	}
	reason := r.reason
	if held, ok := reason.(protocol.Held); ok {
		reason = held.Wire()
	}
	return line(map[string]any{"type": "refusal", "class": r.class, "reason": reason}), nil
}

func reasonOf(r Refusal) bool {
	switch reason := r.reason.(type) {
	case protocol.Held:
		return r.class == "no_memory" && reason.Valid()
	case string:
		switch r.class {
		case "malformed", "unavailable":
			return reason != "" && len(reason) <= MaxLineBytes && utf8.ValidString(reason)
		case "unauthorized":
			return slices.Contains(unauthorizedReasons, reason)
		}
	case map[string]any:
		positive := func(name string) bool { n, ok := reason[name].(uint64); return ok && n > 0 }
		switch r.class {
		case "capacity":
			return len(reason) == 1 && positive("max")
		case "timeout":
			_, ok := reason["budget_ms"].(uint64)
			return len(reason) == 1 && ok
		case "memory":
			cause, _ := reason["cause"].(string)
			return len(reason) == 1 && (positive("limit_bytes") || cause == "machine" || cause == "either")
		case "failed":
			_, status := reason["status"].(int64)
			signal, _ := reason["signal"].(string)
			return len(reason) == 1 && (status || text(signal))
		case "protocol_mismatch":
			builder, _ := reason["builder"].(int)
			client, named := reason["client"].(wirejson.Number)
			return len(reason) == 2 && builder > 0 && (reason["client"] == nil ||
				named && client.Integer() && !strings.HasPrefix(string(client), "-") && client != "0" && len(client) <= 1024)
		}
	}
	return false
}

// Sentence is text as a refusal's sentence: its bytes that are no UTF-8
// replaced, a U+FFFD for each maximal invalid subpart as Elixir's
// String.replace_invalid/1 replaces them, cut between characters to at
// most MaxLineBytes bytes, and never empty.
func Sentence(text string) string {
	if s, _ := Head(ReplaceInvalid(text), MaxLineBytes); s != "" {
		return s
	}
	return "the request was refused"
}

// Head is the longest head of the UTF-8 text s within max bytes that ends
// between characters, and what follows it.
func Head(s string, max int) (string, string) {
	if len(s) <= max {
		return s, ""
	}
	cut := max
	for cut > 0 && s[cut]&0xC0 == 0x80 {
		cut--
	}
	return s[:cut], s[cut:]
}

// ReplaceInvalid is s with each maximal subpart of an ill-formed UTF-8
// sequence replaced by one U+FFFD, as Unicode's practice for
// substitution and Elixir's String.replace_invalid/1 replace them: the
// longest prefix of a well-formed sequence that is cut short is one
// subpart, and any other byte that begins none is one of its own. Go's
// strings.ToValidUTF8 replaces a whole run at once and utf8.DecodeRune a
// byte at a time, so neither is used.
func ReplaceInvalid(s string) string {
	if utf8.ValidString(s) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		if r != utf8.RuneError || size > 1 {
			b.WriteString(s[i : i+size])
			i += size
			continue
		}
		b.WriteRune(utf8.RuneError)
		i += subpart(s[i:])
	}
	return b.String()
}

// subpart is how many bytes of s, which begins no well-formed sequence,
// make its maximal subpart: its lead byte and each continuation byte a
// well-formed sequence of that lead would take there, at least one.
func subpart(s string) int {
	var length int
	lo, hi := byte(0x80), byte(0xBF)
	switch c := s[0]; {
	case c >= 0xC2 && c <= 0xDF:
		length = 2
	case c == 0xE0:
		length, lo = 3, 0xA0
	case c >= 0xE1 && c <= 0xEC, c == 0xEE, c == 0xEF:
		length = 3
	case c == 0xED:
		length, hi = 3, 0x9F
	case c == 0xF0:
		length, lo = 4, 0x90
	case c >= 0xF1 && c <= 0xF3:
		length = 4
	case c == 0xF4:
		length, hi = 4, 0x8F
	default:
		return 1
	}
	n := 1
	for n < length && n < len(s) && s[n] >= lo && s[n] <= hi {
		n++
		lo, hi = 0x80, 0xBF
	}
	return n
}
