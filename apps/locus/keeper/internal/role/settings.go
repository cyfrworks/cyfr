// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import (
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// Settings are the runtime role's, read from its environment by Runtime:
// its identity and key, CYFR's host API, its listener, its pool's
// durations, its attach directory and its log's level and format.
type Settings struct {
	ServiceID       string
	ServiceKey      string // its 64 hexadecimal digits, as written
	HostURL         string // as written
	Bind            string // as written
	Port            int
	IdleTTLMs       int
	WatchdogGraceMs int
	ReleaseGraceMs  int
	AttachDir       string
	LogLevel        string
	LogFormat       string
}

// String is the settings as their names read them, the key as its length
// alone: no format of the settings shows it.
func (s Settings) String() string {
	return fmt.Sprintf("{service_id: %s, service_key: (%d hexadecimal digits), host_url: %s, bind: %s, port: %d, idle_ttl_ms: %d, watchdog_grace_ms: %d, release_grace_ms: %d, attach_dir: %s, log_level: %s, log_format: %s}",
		s.ServiceID, len(s.ServiceKey), s.HostURL, s.Bind, s.Port, s.IdleTTLMs, s.WatchdogGraceMs, s.ReleaseGraceMs, s.AttachDir, s.LogLevel, s.LogFormat)
}

// Format is String under every verb.
func (s Settings) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

// Variable is one name a role reads: its setting, what it accepts
// (Accepted, or for the log's two the values Values), its default, and a
// whole number's range and longest spelling.
type Variable struct {
	Name      string
	Setting   string
	Accepted  string
	Values    []string
	Default   any // nil for a required one, or one with no default
	Required  bool
	Min, Max  int
	MaxLength int // 0 for a number read in any length
}

// The log's levels and formats, a level naming the least severe line kept.
var (
	logLevels  = []string{"error", "info", "debug", "emergency", "alert", "critical", "warning", "notice"}
	logFormats = []string{"text", "json"}
)

// DefaultAttachDir is the attach directory where neither
// LOCUS_RUNTIME_ATTACH_DIR nor the keeper's run folder (KEEPER_RUN_DIR)
// names one.
const DefaultAttachDir = "/run/locus"

// maxWholeLength is the most characters a whole number is read in, a sign
// among them, so no spelling makes the reader convert more than it holds.
const maxWholeLength = 12

// variables are the names the runtime role reads, in the order its reader
// reads them: the runtime's, then the log's. The release grace ends at the
// longest grace the keeper takes (protocol.MaxGraceMs), so no release of
// the role's is one the keeper refuses. tests/fixtures/locus_settings.json
// holds each.
var variables = append([]Variable{
	{Name: "LOCUS_RUNTIME_SERVICE_ID", Setting: "service_id", Accepted: "`wrk_` followed by 1 to 64 letters, digits, `_` or `-`", Default: "wrk_local"},
	{Name: "LOCUS_RUNTIME_KEY", Setting: "service_key", Accepted: "exactly 64 hexadecimal digits (the derived worker key)", Required: true},
	{Name: "LOCUS_RUNTIME_HOST_API_URL", Setting: "host_url", Accepted: "an http or https URL with a host name or IPv4 address and no path", Required: true},
	{Name: "LOCUS_RUNTIME_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "127.0.0.1"},
	{Name: "LOCUS_RUNTIME_PORT", Setting: "port", Accepted: "an integer from 0 to 65535", Default: 4200, Min: 0, Max: 65535, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_IDLE_TTL_MS", Setting: "idle_ttl_ms", Accepted: "a whole number of milliseconds", Default: 900000, Min: 1, Max: 86400000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_WATCHDOG_GRACE_MS", Setting: "watchdog_grace_ms", Accepted: "a whole number of milliseconds", Default: 5000, Min: 1, Max: 600000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_RELEASE_GRACE_MS", Setting: "release_grace_ms", Accepted: "a whole number of milliseconds", Default: 2000, Min: 1, Max: protocol.MaxGraceMs, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_ATTACH_DIR", Setting: "attach_dir", Accepted: "a clean absolute directory path", Default: DefaultAttachDir},
}, logVariables...)

// buildsVariables are the names the builds role reads, in the order
// Locus.Config reads them: the builds', then the log's. The port is read
// in any length, as Elixir's Integer.parse/1 reads one.
// tests/fixtures/locus_settings.json's builds section holds each, and
// Locus.Config is held to it.
var buildsVariables = append([]Variable{
	{Name: "LOCUS_BUILDS_KEY", Setting: "request_key", Accepted: "64 hexadecimal digits (a 32-byte key)", Required: true},
	{Name: "LOCUS_BUILDS_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "0.0.0.0"},
	{Name: "LOCUS_BUILDS_PORT", Setting: "port", Accepted: "a port from 0 to 65535", Default: 4100, Min: 0, Max: 65535},
	{Name: "LOCUS_BUILDS_TIMEOUT_MS", Setting: "timeout_ms", Accepted: "a whole number of milliseconds", Default: 270000, Min: 1000, Max: 600000, MaxLength: maxWholeLength},
	{Name: "LOCUS_BUILDS_MAX_CONCURRENT", Setting: "max_concurrent", Accepted: "a whole number of builds", Default: 2, Min: 1, Max: 1024, MaxLength: maxWholeLength},
	{Name: "LOCUS_BUILDS_CARGO_SEED", Setting: "cargo_seed", Accepted: "a directory"},
}, logVariables...)

// backendsVariables are the names the backends role reads, in the order
// Backends reads them: the backends', then the log's. The port is read as
// the builds role reads its own. tests/fixtures/locus_settings.json's
// backends section holds each.
var backendsVariables = append([]Variable{
	{Name: "LOCUS_BACKENDS_KEY", Setting: "keys", Accepted: "64 hexadecimal digits (a 32-byte key)", Required: true},
	{Name: "LOCUS_BACKENDS_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "0.0.0.0"},
	{Name: "LOCUS_BACKENDS_PORT", Setting: "port", Accepted: "a port from 0 to 65535", Default: 4101, Min: 0, Max: 65535},
}, logVariables...)

// logVariables are the log's names, which every role reads after its own.
var logVariables = []Variable{
	{Name: "LOCUS_LOG_LEVEL", Setting: "log_level", Values: logLevels, Default: "info"},
	{Name: "LOCUS_LOG_FORMAT", Setting: "log_format", Values: logFormats, Default: "text"},
}

// controlPlaneOnly are the names only CYFR's control plane may hold: a
// role that sees one of them, whatever its value, was given more than it
// holds.
var controlPlaneOnly = []string{"CYFR_DATABASE_URL", "CYFR_CRYPTO_KEYRING", "CYFR_LOCUS_RUNTIME_ROOT", "CYFR_LOCUS_BUILDS_KEY", "CYFR_LOCUS_BACKENDS_KEY"}

var (
	serviceIDPattern = regexp.MustCompile(`^wrk_[A-Za-z0-9_-]{1,64}$`)
	keyPattern       = regexp.MustCompile(`^[0-9A-Fa-f]{64}$`)
	portPattern      = regexp.MustCompile(`^[+-]?[0-9]+$`)
	wholePattern     = regexp.MustCompile(`^[0-9]+$`)
)

// Runtime reads the runtime role's settings from environ, each value with
// the white space around it trimmed and a value of white space alone
// unset, or refuses them with the message the boot prints: it names the
// variable, never the key. A control-plane name or a LOCUS_ name the role
// does not read refuses whatever its value. The host API's URL is read
// as workerwire.HostURL reads the address CYFR is called at. The attach
// directory is the
// run folder KEEPER_RUN_DIR names, read as written, where
// LOCUS_RUNTIME_ATTACH_DIR names none, and DefaultAttachDir where neither
// does.
func Runtime(environ []string) (Settings, error) {
	env, err := environment(environ, variables)
	if err != nil {
		return Settings{}, err
	}
	text := func(name string) (string, bool) { return trimmed(env, name) }
	named := func(name string) Variable { return variable(variables, name) }
	malformed := func(name string) error { return errors.New(name + " must be " + named(name).Accepted) }
	or := func(name string) string { return orDefault(env, variables, name) }

	var s Settings
	key, ok := text("LOCUS_RUNTIME_KEY")
	if !ok {
		return Settings{}, errNoKey
	}
	s.ServiceKey = key
	s.Port = named("LOCUS_RUNTIME_PORT").Default.(int)
	if port, ok := text("LOCUS_RUNTIME_PORT"); ok {
		v := named("LOCUS_RUNTIME_PORT")
		n, err := strconv.Atoi(port)
		if len(port) > v.MaxLength || !portPattern.MatchString(port) || err != nil || n < v.Min || n > v.Max {
			return Settings{}, malformed(v.Name)
		}
		s.Port = n
	}
	s.ServiceID = or("LOCUS_RUNTIME_SERVICE_ID")
	if !serviceIDPattern.MatchString(s.ServiceID) {
		return Settings{}, malformed("LOCUS_RUNTIME_SERVICE_ID")
	}
	if !keyPattern.MatchString(s.ServiceKey) {
		return Settings{}, malformed("LOCUS_RUNTIME_KEY")
	}
	url, ok := text("LOCUS_RUNTIME_HOST_API_URL")
	if !ok {
		return Settings{}, errors.New("LOCUS_RUNTIME_HOST_API_URL is not set")
	}
	if _, ok := workerwire.HostURL(url); !ok {
		return Settings{}, malformed("LOCUS_RUNTIME_HOST_API_URL")
	}
	s.HostURL = url
	s.Bind = or("LOCUS_RUNTIME_BIND")
	if _, ok := pinned.Family(s.Bind); !ok {
		return Settings{}, malformed("LOCUS_RUNTIME_BIND")
	}
	for _, d := range []struct {
		name string
		to   *int
	}{{"LOCUS_RUNTIME_IDLE_TTL_MS", &s.IdleTTLMs}, {"LOCUS_RUNTIME_WATCHDOG_GRACE_MS", &s.WatchdogGraceMs}, {"LOCUS_RUNTIME_RELEASE_GRACE_MS", &s.ReleaseGraceMs}} {
		if *d.to, err = whole(env, named(d.name)); err != nil {
			return Settings{}, err
		}
	}
	if dir, ok := text("LOCUS_RUNTIME_ATTACH_DIR"); ok {
		if !cleanAbsolute(dir) {
			return Settings{}, malformed("LOCUS_RUNTIME_ATTACH_DIR")
		}
		s.AttachDir = dir
	} else if dir := env[protocol.RunDirEnv]; dir != "" {
		if !cleanAbsolute(dir) {
			return Settings{}, errors.New(protocol.RunDirEnv + " must be " + named("LOCUS_RUNTIME_ATTACH_DIR").Accepted)
		}
		s.AttachDir = dir
	} else {
		s.AttachDir = DefaultAttachDir
	}
	if s.LogLevel, s.LogFormat, err = logSettings(env); err != nil {
		return Settings{}, err
	}
	return s, nil
}

// BuildsSettings are the builds role's, read from its environment by
// Builds: the key build requests are verified with, its listener, a
// build's ceiling, how many builds run at once, the Cargo home a Rust
// build starts from, its keeper's attach directory and its log's level
// and format. The configured key is kept nowhere: RequestKey is derived
// from it once.
type BuildsSettings struct {
	RequestKey    macenvelope.Key // builderprotocol.RequestKey of the configured key
	Bind          string          // as written
	Port          int
	TimeoutMs     int
	MaxConcurrent int
	CargoSeed     string // empty for none
	AttachDir     string
	LogLevel      string
	LogFormat     string
}

// String is the settings as their names read them, the request key as
// macenvelope.Key shows one, which is never its bytes.
func (s BuildsSettings) String() string {
	return fmt.Sprintf("{request_key: %v, bind: %s, port: %d, timeout_ms: %d, max_concurrent: %d, cargo_seed: %s, attach_dir: %s, log_level: %s, log_format: %s}",
		s.RequestKey, s.Bind, s.Port, s.TimeoutMs, s.MaxConcurrent, s.CargoSeed, s.AttachDir, s.LogLevel, s.LogFormat)
}

// Format is String under every verb.
func (s BuildsSettings) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

// Builds reads the builds role's settings from environ as Runtime reads
// the runtime's, or refuses them with the message the boot prints, which
// names the variable and never the key. Its port is a decimal integer of
// any length, a sign before it and leading zeros allowed. Where several
// values refuse, the message is Locus.Config.from_env/2's, the first in
// its order: a control-plane name, a LOCUS_ name the role does not read,
// the key, the bind, the port, the timeout, the concurrency, no key at
// all, the log's level, the log's format; then the attach directory, the
// keeper's run folder (KEEPER_RUN_DIR), else DefaultAttachDir, which no
// LOCUS_BUILDS_ name sets.
func Builds(environ []string) (BuildsSettings, error) {
	env, err := environment(environ, buildsVariables)
	if err != nil {
		return BuildsSettings{}, err
	}
	named := func(name string) Variable { return variable(buildsVariables, name) }

	var s BuildsSettings
	text, keyed := trimmed(env, "LOCUS_BUILDS_KEY")
	if keyed {
		root, ok := macenvelope.DecodeRoot(text)
		if !ok {
			return BuildsSettings{}, errors.New("LOCUS_BUILDS_KEY must be " + named("LOCUS_BUILDS_KEY").Accepted + ".")
		}
		s.RequestKey = builderprotocol.RequestKey(root)
	}
	s.Bind = orDefault(env, buildsVariables, "LOCUS_BUILDS_BIND")
	if _, ok := pinned.Family(s.Bind); !ok {
		return BuildsSettings{}, fmt.Errorf("LOCUS_BUILDS_BIND=%s is not %s.", inspect(s.Bind), named("LOCUS_BUILDS_BIND").Accepted)
	}
	port := named("LOCUS_BUILDS_PORT")
	s.Port = port.Default.(int)
	if text, ok := trimmed(env, port.Name); ok {
		if s.Port, ok = integerIn(text, port.Min, port.Max); !ok {
			return BuildsSettings{}, fmt.Errorf("%s=%s is not %s.", port.Name, inspect(text), port.Accepted)
		}
	}
	if s.TimeoutMs, err = whole(env, named("LOCUS_BUILDS_TIMEOUT_MS")); err != nil {
		return BuildsSettings{}, err
	}
	if s.MaxConcurrent, err = whole(env, named("LOCUS_BUILDS_MAX_CONCURRENT")); err != nil {
		return BuildsSettings{}, err
	}
	s.CargoSeed, _ = trimmed(env, "LOCUS_BUILDS_CARGO_SEED")
	if !keyed {
		return BuildsSettings{}, errNoBuildsKey
	}
	if s.LogLevel, s.LogFormat, err = logSettings(env); err != nil {
		return BuildsSettings{}, err
	}
	s.AttachDir = DefaultAttachDir
	if dir := env[protocol.RunDirEnv]; dir != "" {
		if !cleanAbsolute(dir) {
			return BuildsSettings{}, errors.New(protocol.RunDirEnv + " must be a clean absolute directory path")
		}
		s.AttachDir = dir
	}
	return s, nil
}

// errNoKey refuses a release that holds no role's key, so serves nothing.
var errNoKey = errors.New("LOCUS_RUNTIME_KEY, LOCUS_BUILDS_KEY and LOCUS_BACKENDS_KEY are all unset; a server serves the runtime with the first, builds with the second and backends with the third (64 hexadecimal digits each: the key `mix cyfr.locus.runtime_key` derives from CYFR_LOCUS_RUNTIME_ROOT, and the same key as CYFR_LOCUS_BUILDS_KEY or CYFR_LOCUS_BACKENDS_KEY on the server).")

// errNoBuildsKey refuses a builds release that holds neither the builds
// key nor the backends key, as Locus.Config's release refuses one.
var errNoBuildsKey = errors.New("LOCUS_BUILDS_KEY and LOCUS_BACKENDS_KEY are both unset; a server serves builds with the first and backends with the second (64 hexadecimal digits each: the same key as CYFR_LOCUS_BUILDS_KEY or CYFR_LOCUS_BACKENDS_KEY on the server).")

// environment is environ as each name's last value, or the refusal of a
// control-plane name in it or of a LOCUS_ name vars lacks, whatever its
// value: the control plane's first, in controlPlaneOnly's order, then the
// unknown names, sorted.
func environment(environ []string, vars []Variable) (map[string]string, error) {
	env := map[string]string{}
	var names []string
	for _, kv := range environ {
		name, value, _ := strings.Cut(kv, "=")
		if _, seen := env[name]; !seen {
			names = append(names, name)
		}
		env[name] = value
	}
	var refused []string
	for _, name := range controlPlaneOnly {
		if _, ok := env[name]; ok {
			refused = append(refused, name)
		}
	}
	if len(refused) > 0 {
		return nil, fmt.Errorf("the locus release must not see %s: the database, the keyring, the runtime's root and the control plane's builds and backends keys are CYFR's", strings.Join(refused, ", "))
	}
	var unknown []string
	for _, name := range names {
		if strings.HasPrefix(name, "LOCUS_") && !slices.ContainsFunc(vars, func(v Variable) bool { return v.Name == name }) {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) > 0 {
		slices.Sort(unknown)
		verb := "are"
		if len(unknown) == 1 {
			verb = "is"
		}
		return nil, fmt.Errorf("%s %s not a variable the locus release reads: remove it, or use the name .env.locus.example gives", strings.Join(unknown, ", "), verb)
	}
	return env, nil
}

// trimmed is the named value with the white space around it trimmed, and
// whether any is left: white space alone is unset.
func trimmed(env map[string]string, name string) (string, bool) {
	v := strings.TrimSpace(env[name])
	return v, v != ""
}

// variable is the row of vars that name names.
func variable(vars []Variable, name string) Variable {
	return vars[slices.IndexFunc(vars, func(v Variable) bool { return v.Name == name })]
}

// orDefault is the named value, trimmed, or its row's default where it is
// unset.
func orDefault(env map[string]string, vars []Variable, name string) string {
	if v, ok := trimmed(env, name); ok {
		return v
	}
	return variable(vars, name).Default.(string)
}

// whole is v's whole number, its default where it is unset, or the
// refusal of a value that is not v.Accepted in v.MaxLength characters
// from v.Min to v.Max.
func whole(env map[string]string, v Variable) (int, error) {
	value, ok := trimmed(env, v.Name)
	if !ok {
		return v.Default.(int), nil
	}
	n, err := strconv.Atoi(value)
	if len(value) > v.MaxLength || !wholePattern.MatchString(value) || err != nil || n < v.Min || n > v.Max {
		return 0, fmt.Errorf("%s=%s must be %s from %d to %d.", v.Name, inspect(value), v.Accepted, v.Min, v.Max)
	}
	return n, nil
}

// integerIn is text read as Elixir's Integer.parse/1 reads a whole value,
// a decimal integer of any length with a sign before it allowed, and
// whether it is from min to max (max not negative): the digits past the
// leading zeros are counted before any is converted, so no spelling
// converts more than an int holds.
func integerIn(text string, min, max int) (int, bool) {
	if !portPattern.MatchString(text) {
		return 0, false
	}
	digits := strings.TrimLeft(strings.TrimLeft(text, "+-"), "0")
	if len(digits) > len(strconv.Itoa(max)) {
		return 0, false
	}
	n, _ := strconv.Atoi("0" + digits)
	if text[0] == '-' {
		n = -n
	}
	return n, n >= min && n <= max
}

// logSettings are the log's level and format, each its default where it
// is unset, or the refusal of one the log does not take.
func logSettings(env map[string]string) (level, format string, err error) {
	level = orDefault(env, logVariables, "LOCUS_LOG_LEVEL")
	if !slices.Contains(logLevels, level) {
		return "", "", fmt.Errorf("LOCUS_LOG_LEVEL=%s is not a Logger level; use one of %s.", inspect(level), strings.Join(logLevels, ", "))
	}
	format = orDefault(env, logVariables, "LOCUS_LOG_FORMAT")
	if !slices.Contains(logFormats, format) {
		return "", "", fmt.Errorf("LOCUS_LOG_FORMAT=%s is not a log format; use %s.", inspect(format), strings.Join(logFormats, " or "))
	}
	return level, format, nil
}

// cleanAbsolute is whether dir is an absolute path with no dot segment,
// doubled slash or trailing slash.
func cleanAbsolute(dir string) bool {
	return filepath.IsAbs(dir) && filepath.Clean(dir) == dir
}

// Elixir's Inspect.Opts defaults, which inspect/1 shows a binary under:
// the characters a string is shown in, and the bytes a binary that is no
// printable string is.
const (
	printableLimit = 4096
	byteLimit      = 200
)

// inspect is a refused value as Elixir's inspect/1 shows it, so a message
// is Locus.Config's: a string whose first printableLimit characters are
// printable (String.printable?/2) in double quotes, escaped as
// Code.Identifier.escape/3 escapes it and ending in <> ... past the limit;
// any other value its bytes in decimal, <<52, 49>>, ending in , ... past
// byteLimit.
func inspect(value string) string {
	if !printable(value) {
		b := []byte("<<")
		for i := 0; i < len(value); i++ {
			if i == byteLimit {
				b = append(b, ", ..."...)
				break
			}
			if i > 0 {
				b = append(b, ", "...)
			}
			b = strconv.AppendInt(b, int64(value[i]), 10)
		}
		return string(append(b, ">>"...))
	}
	b := []byte{'"'}
	for count, i := 0, 0; i < len(value); count++ {
		if count == printableLimit {
			return string(append(b, `" <> ...`...))
		}
		// #{ is one step of the limit, as Elixir counts it.
		if strings.HasPrefix(value[i:], "#{") {
			b, i = append(b, `\#{`...), i+2
			continue
		}
		r, size := utf8.DecodeRuneInString(value[i:])
		if escaped, ok := escapes[r]; ok {
			b = append(b, escaped...)
		} else if size == 1 && r == utf8.RuneError {
			b = appendHex(append(b, `\x`...), uint32(value[i]), 2)
		} else {
			b = appendChar(b, r)
		}
		i += size
	}
	return string(append(b, '"'))
}

// escapes are the characters a string shows escaped by a letter, its
// double quote and backslash among them (Code.Identifier's escape_map/1).
var escapes = map[rune]string{
	'"': `\"`, '\\': `\\`, '\a': `\a`, '\b': `\b`, 0x7f: `\d`, 0x1b: `\e`,
	'\f': `\f`, '\n': `\n`, '\r': `\r`, '\t': `\t`, '\v': `\v`,
}

// printable is String.printable?/2 at printableLimit characters: whether
// each of the first is printable ASCII, one escapes shows by a letter, or
// a code point from U+00A0 to U+D7FF, U+E000 to U+FFFD or U+10000 on.
func printable(value string) bool {
	for count, i := 0, 0; i < len(value) && count < printableLimit; count++ {
		r, size := utf8.DecodeRuneInString(value[i:])
		if _, escaped := escapes[r]; size == 1 && r == utf8.RuneError || !(r >= 0x20 && r <= 0x7e || escaped || printableRange(r)) {
			return false
		}
		i += size
	}
	return true
}

func printableRange(r rune) bool {
	return r >= 0xa0 && r <= 0xd7ff || r >= 0xe000 && r <= 0xfffd || r >= 0x10000
}

// appendChar is Code.Identifier's escape_char/2: a code point Elixir
// shows as \uXXXX because it looks like another or like none (spaces,
// joiners, bidirectional controls), a printable one as itself, and any
// other as \xHH, \x{HHHH} or \x{HHHHHH}, \0 for NUL.
func appendChar(b []byte, r rune) []byte {
	switch {
	case r == 0:
		return append(b, `\0`...)
	case r == 0xfeff || r >= 0x2061 && r <= 0x2064 || r == 0x061c || r == 0x200e || r == 0x200f ||
		r >= 0x202a && r <= 0x202e || r >= 0x2066 && r <= 0x2069 || r >= 0xfff9 && r <= 0xfffc ||
		r == 0x200c || r == 0x200d || r == 0x034f || r == 0x00a0 || r == 0x200b || r == 0x2060 ||
		r == 0x2028 || r == 0x2029 || r >= 0x2000 && r <= 0x200a || r == 0x205f:
		return appendHex(append(b, `\u`...), uint32(r), 4)
	case r >= 0x20 && r <= 0x7e || printableRange(r):
		return utf8.AppendRune(b, r)
	case r < 0x100:
		return appendHex(append(b, `\x`...), uint32(r), 2)
	case r < 0x10000:
		return append(appendHex(append(b, `\x{`...), uint32(r), 4), '}')
	default:
		return append(appendHex(append(b, `\x{`...), uint32(r), 6), '}')
	}
}

// appendHex appends n as digits upper-case hexadecimal digits.
func appendHex(b []byte, n uint32, digits int) []byte {
	for shift := 4 * (digits - 1); shift >= 0; shift -= 4 {
		b = append(b, "0123456789ABCDEF"[n>>shift&0xf])
	}
	return b
}

// BackendsSettings are the backends role's, read from its environment by
// Backends: its keys, its listener, its keeper's attach directory and its
// log's level and format. The configured key is held only within Keys,
// which shows none of it: an owner's key is derived from it where a
// header is verified (locusbackends).
type BackendsSettings struct {
	Keys      locusbackends.Keys
	Bind      string // as written
	Port      int
	AttachDir string
	LogLevel  string
	LogFormat string
}

// String is the settings as their names read them, the keys as Keys shows
// them, which is never their bytes.
func (s BackendsSettings) String() string {
	return fmt.Sprintf("{keys: %v, bind: %s, port: %d, attach_dir: %s, log_level: %s, log_format: %s}",
		s.Keys, s.Bind, s.Port, s.AttachDir, s.LogLevel, s.LogFormat)
}

// Format is String under every verb.
func (s BackendsSettings) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

// Backends reads the backends role's settings from environ as Builds reads
// the builds role's, or refuses them with the message the boot prints,
// which names the variable and never the key. Where several values
// refuse, the message is the first in this order: a control-plane name, a
// LOCUS_ name the role does not read, the key, the bind, the port, no key
// at all, the log's level, the log's format, the keeper's run folder
// (KEEPER_RUN_DIR), which is the attach directory, else DefaultAttachDir.
func Backends(environ []string) (BackendsSettings, error) {
	env, err := environment(environ, backendsVariables)
	if err != nil {
		return BackendsSettings{}, err
	}
	named := func(name string) Variable { return variable(backendsVariables, name) }

	var s BackendsSettings
	text, keyed := trimmed(env, "LOCUS_BACKENDS_KEY")
	if keyed {
		root, ok := macenvelope.DecodeRoot(text)
		if !ok {
			return BackendsSettings{}, errors.New("LOCUS_BACKENDS_KEY must be " + named("LOCUS_BACKENDS_KEY").Accepted + ".")
		}
		s.Keys = locusbackends.NewKeys(root)
	}
	s.Bind = orDefault(env, backendsVariables, "LOCUS_BACKENDS_BIND")
	if _, ok := pinned.Family(s.Bind); !ok {
		return BackendsSettings{}, fmt.Errorf("LOCUS_BACKENDS_BIND=%s is not %s.", inspect(s.Bind), named("LOCUS_BACKENDS_BIND").Accepted)
	}
	port := named("LOCUS_BACKENDS_PORT")
	s.Port = port.Default.(int)
	if text, ok := trimmed(env, port.Name); ok {
		if s.Port, ok = integerIn(text, port.Min, port.Max); !ok {
			return BackendsSettings{}, fmt.Errorf("%s=%s is not %s.", port.Name, inspect(text), port.Accepted)
		}
	}
	if !keyed {
		return BackendsSettings{}, errNoBackendsKey
	}
	if s.LogLevel, s.LogFormat, err = logSettings(env); err != nil {
		return BackendsSettings{}, err
	}
	s.AttachDir = DefaultAttachDir
	if dir := env[protocol.RunDirEnv]; dir != "" {
		if !cleanAbsolute(dir) {
			return BackendsSettings{}, errors.New(protocol.RunDirEnv + " must be a clean absolute directory path")
		}
		s.AttachDir = dir
	}
	return s, nil
}

// errNoBackendsKey refuses a backends role given no key, which serves
// nothing.
var errNoBackendsKey = errors.New("LOCUS_BACKENDS_KEY is unset; the backends role serves with it (64 hexadecimal digits: the same key as CYFR_LOCUS_BACKENDS_KEY on the server).")
