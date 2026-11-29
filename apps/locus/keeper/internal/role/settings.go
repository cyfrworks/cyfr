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

	"github.com/cyfr/locus/keeper/internal/protocol"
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
	LogLevels  = []string{"error", "info", "debug", "emergency", "alert", "critical", "warning", "notice"}
	LogFormats = []string{"text", "json"}
)

// DefaultAttachDir is the attach directory where neither
// LOCUS_RUNTIME_ATTACH_DIR nor the keeper's run folder (KEEPER_RUN_DIR)
// names one.
const DefaultAttachDir = "/run/locus"

// maxWholeLength is the most characters a whole number is read in, a sign
// among them, so no spelling makes the reader convert more than it holds.
const maxWholeLength = 12

// Variables are the names the runtime role reads, in the order its reader
// reads them: the runtime's, then the log's. The release grace ends at the
// longest grace the keeper takes (protocol.MaxGraceMs), so no release of
// the role's is one the keeper refuses. tests/fixtures/locus_settings.json
// holds each, and Locus.Config is held to the same file.
var Variables = append([]Variable{
	{Name: "LOCUS_RUNTIME_SERVICE_ID", Setting: "service_id", Accepted: "`wrk_` followed by 1 to 64 letters, digits, `_` or `-`", Default: "wrk_local"},
	{Name: "LOCUS_RUNTIME_KEY", Setting: "service_key", Accepted: "exactly 64 hexadecimal digits (the derived worker key)", Required: true},
	{Name: "LOCUS_RUNTIME_HOST_API_URL", Setting: "host_url", Accepted: "an http or https URL with a host and no path", Required: true},
	{Name: "LOCUS_RUNTIME_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "127.0.0.1"},
	{Name: "LOCUS_RUNTIME_PORT", Setting: "port", Accepted: "an integer from 0 to 65535", Default: 4200, Min: 0, Max: 65535, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_IDLE_TTL_MS", Setting: "idle_ttl_ms", Accepted: "a whole number of milliseconds", Default: 900000, Min: 1, Max: 86400000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_WATCHDOG_GRACE_MS", Setting: "watchdog_grace_ms", Accepted: "a whole number of milliseconds", Default: 5000, Min: 1, Max: 600000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_RELEASE_GRACE_MS", Setting: "release_grace_ms", Accepted: "a whole number of milliseconds", Default: 2000, Min: 1, Max: protocol.MaxGraceMs, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_ATTACH_DIR", Setting: "attach_dir", Accepted: "a clean absolute directory path", Default: DefaultAttachDir},
}, logVariables...)

// BuildsVariables are the names the builds role reads, in the order
// Locus.Config reads them: the builds', then the log's. The port is read
// in any length, as Elixir's Integer.parse/1 reads one.
// tests/fixtures/locus_settings.json's builds section holds each, and
// Locus.Config is held to it.
var BuildsVariables = append([]Variable{
	{Name: "LOCUS_BUILDS_KEY", Setting: "key", Accepted: "64 hexadecimal digits (a 32-byte key)", Required: true},
	{Name: "LOCUS_BUILDS_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "0.0.0.0"},
	{Name: "LOCUS_BUILDS_PORT", Setting: "port", Accepted: "a port from 1 to 65535", Default: 4100, Min: 1, Max: 65535},
	{Name: "LOCUS_BUILDS_TIMEOUT_MS", Setting: "timeout_ms", Accepted: "a whole number of milliseconds", Default: 270000, Min: 1000, Max: 600000, MaxLength: maxWholeLength},
	{Name: "LOCUS_BUILDS_MAX_CONCURRENT", Setting: "max_concurrent", Accepted: "a whole number of builds", Default: 2, Min: 1, Max: 1024, MaxLength: maxWholeLength},
	{Name: "LOCUS_BUILDS_CARGO_SEED", Setting: "cargo_seed", Accepted: "a directory"},
}, logVariables...)

// logVariables are the log's names, which every role reads after its own.
var logVariables = []Variable{
	{Name: "LOCUS_LOG_LEVEL", Setting: "log_level", Values: LogLevels, Default: "info"},
	{Name: "LOCUS_LOG_FORMAT", Setting: "log_format", Values: LogFormats, Default: "text"},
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
// does not read refuses whatever its value. The attach directory is the
// run folder KEEPER_RUN_DIR names, read as written, where
// LOCUS_RUNTIME_ATTACH_DIR names none, and DefaultAttachDir where neither
// does.
func Runtime(environ []string) (Settings, error) {
	env, err := environment(environ, Variables)
	if err != nil {
		return Settings{}, err
	}
	text := func(name string) (string, bool) { return trimmed(env, name) }
	named := func(name string) Variable { return variable(Variables, name) }
	malformed := func(name string) error { return errors.New(name + " must be " + named(name).Accepted) }
	or := func(name string) string { return orDefault(env, Variables, name) }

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
	if _, ok := workerwire.BaseURL(url); !ok {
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
// Builds: its key, its listener, a build's ceiling, how many builds run at
// once, the Cargo home a Rust build starts from, and its log's level and
// format.
type BuildsSettings struct {
	Key           string // its 64 hexadecimal digits, as written
	Bind          string // as written
	Port          int
	TimeoutMs     int
	MaxConcurrent int
	CargoSeed     string // empty for none
	LogLevel      string
	LogFormat     string
}

// String is the settings as their names read them, the key as its length
// alone: no format of the settings shows it.
func (s BuildsSettings) String() string {
	return fmt.Sprintf("{key: (%d hexadecimal digits), bind: %s, port: %d, timeout_ms: %d, max_concurrent: %d, cargo_seed: %s, log_level: %s, log_format: %s}",
		len(s.Key), s.Bind, s.Port, s.TimeoutMs, s.MaxConcurrent, s.CargoSeed, s.LogLevel, s.LogFormat)
}

// Format is String under every verb.
func (s BuildsSettings) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

// Builds reads the builds role's settings from environ as Runtime reads
// the runtime's, or refuses them with the message the boot prints, which
// names the variable and never the key. Its port is a decimal integer of
// any length, a sign before it and leading zeros allowed.
func Builds(environ []string) (BuildsSettings, error) {
	env, err := environment(environ, BuildsVariables)
	if err != nil {
		return BuildsSettings{}, err
	}
	named := func(name string) Variable { return variable(BuildsVariables, name) }

	var s BuildsSettings
	key, ok := trimmed(env, "LOCUS_BUILDS_KEY")
	if !ok {
		return BuildsSettings{}, errNoKey
	}
	if _, ok := macenvelope.DecodeRoot(key); !ok {
		return BuildsSettings{}, errors.New("LOCUS_BUILDS_KEY must be " + named("LOCUS_BUILDS_KEY").Accepted + ".")
	}
	s.Key = key
	s.Bind = orDefault(env, BuildsVariables, "LOCUS_BUILDS_BIND")
	if _, ok := pinned.Family(s.Bind); !ok {
		return BuildsSettings{}, fmt.Errorf("LOCUS_BUILDS_BIND=%s is not %s.", quote(s.Bind), named("LOCUS_BUILDS_BIND").Accepted)
	}
	port := named("LOCUS_BUILDS_PORT")
	s.Port = port.Default.(int)
	if text, ok := trimmed(env, port.Name); ok {
		if s.Port, ok = integerIn(text, port.Min, port.Max); !ok {
			return BuildsSettings{}, fmt.Errorf("%s=%s is not %s.", port.Name, quote(text), port.Accepted)
		}
	}
	if s.TimeoutMs, err = whole(env, named("LOCUS_BUILDS_TIMEOUT_MS")); err != nil {
		return BuildsSettings{}, err
	}
	if s.MaxConcurrent, err = whole(env, named("LOCUS_BUILDS_MAX_CONCURRENT")); err != nil {
		return BuildsSettings{}, err
	}
	s.CargoSeed, _ = trimmed(env, "LOCUS_BUILDS_CARGO_SEED")
	if s.LogLevel, s.LogFormat, err = logSettings(env); err != nil {
		return BuildsSettings{}, err
	}
	return s, nil
}

// errNoKey refuses a release that holds no role's key, so serves nothing.
var errNoKey = errors.New("LOCUS_RUNTIME_KEY, LOCUS_BUILDS_KEY and LOCUS_BACKENDS_KEY are all unset; a server serves the runtime with the first, builds with the second and backends with the third (64 hexadecimal digits each: the key `mix cyfr.locus.runtime_key` derives from CYFR_LOCUS_RUNTIME_ROOT, and the same key as CYFR_LOCUS_BUILDS_KEY or CYFR_LOCUS_BACKENDS_KEY on the server).")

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
		return 0, fmt.Errorf("%s=%s must be %s from %d to %d.", v.Name, quote(value), v.Accepted, v.Min, v.Max)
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
	if !slices.Contains(LogLevels, level) {
		return "", "", fmt.Errorf("LOCUS_LOG_LEVEL=%s is not a Logger level; use one of %s.", quote(level), strings.Join(LogLevels, ", "))
	}
	format = orDefault(env, logVariables, "LOCUS_LOG_FORMAT")
	if !slices.Contains(LogFormats, format) {
		return "", "", fmt.Errorf("LOCUS_LOG_FORMAT=%s is not a log format; use %s.", quote(format), strings.Join(LogFormats, " or "))
	}
	return level, format, nil
}

// cleanAbsolute is whether dir is an absolute path with no dot segment,
// doubled slash or trailing slash.
func cleanAbsolute(dir string) bool {
	return filepath.IsAbs(dir) && filepath.Clean(dir) == dir
}

// quote is a refused value as its message shows it, in double quotes.
func quote(value string) string { return strconv.Quote(value) }
