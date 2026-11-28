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

// Variable is one name the runtime role reads: its setting, what it
// accepts (Accepted, or for the log's two the values Values), its default,
// and a whole number's range and longest spelling.
type Variable struct {
	Name      string
	Setting   string
	Accepted  string
	Values    []string
	Default   any // nil for a required one
	Required  bool
	Min, Max  int
	MaxLength int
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
var Variables = []Variable{
	{Name: "LOCUS_RUNTIME_SERVICE_ID", Setting: "service_id", Accepted: "`wrk_` followed by 1 to 64 letters, digits, `_` or `-`", Default: "wrk_local"},
	{Name: "LOCUS_RUNTIME_KEY", Setting: "service_key", Accepted: "exactly 64 hexadecimal digits (the derived worker key)", Required: true},
	{Name: "LOCUS_RUNTIME_HOST_API_URL", Setting: "host_url", Accepted: "an http or https URL with a host and no path", Required: true},
	{Name: "LOCUS_RUNTIME_BIND", Setting: "bind", Accepted: "an IPv4 or IPv6 address", Default: "127.0.0.1"},
	{Name: "LOCUS_RUNTIME_PORT", Setting: "port", Accepted: "an integer from 0 to 65535", Default: 4200, Min: 0, Max: 65535, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_IDLE_TTL_MS", Setting: "idle_ttl_ms", Accepted: "a whole number of milliseconds", Default: 900000, Min: 1, Max: 86400000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_WATCHDOG_GRACE_MS", Setting: "watchdog_grace_ms", Accepted: "a whole number of milliseconds", Default: 5000, Min: 1, Max: 600000, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_RELEASE_GRACE_MS", Setting: "release_grace_ms", Accepted: "a whole number of milliseconds", Default: 2000, Min: 1, Max: protocol.MaxGraceMs, MaxLength: maxWholeLength},
	{Name: "LOCUS_RUNTIME_ATTACH_DIR", Setting: "attach_dir", Accepted: "a clean absolute directory path", Default: DefaultAttachDir},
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
		return Settings{}, fmt.Errorf("the locus release must not see %s: the database, the keyring, the runtime's root and the control plane's builds and backends keys are CYFR's", strings.Join(refused, ", "))
	}
	var unknown []string
	for _, name := range names {
		if strings.HasPrefix(name, "LOCUS_") && !slices.ContainsFunc(Variables, func(v Variable) bool { return v.Name == name }) {
			unknown = append(unknown, name)
		}
	}
	if len(unknown) > 0 {
		slices.Sort(unknown)
		verb := "are"
		if len(unknown) == 1 {
			verb = "is"
		}
		return Settings{}, fmt.Errorf("%s %s not a variable the locus release reads: remove it, or use the name .env.locus.example gives", strings.Join(unknown, ", "), verb)
	}

	text := func(name string) (string, bool) {
		v := strings.TrimSpace(env[name])
		return v, v != ""
	}
	named := func(name string) Variable {
		i := slices.IndexFunc(Variables, func(v Variable) bool { return v.Name == name })
		return Variables[i]
	}
	malformed := func(name string) error { return errors.New(name + " must be " + named(name).Accepted) }
	or := func(name string) string {
		if v, ok := text(name); ok {
			return v
		}
		return named(name).Default.(string)
	}

	var s Settings
	key, ok := text("LOCUS_RUNTIME_KEY")
	if !ok {
		return Settings{}, errors.New("LOCUS_RUNTIME_KEY, LOCUS_BUILDS_KEY and LOCUS_BACKENDS_KEY are all unset; a server serves the runtime with the first, builds with the second and backends with the third (64 hexadecimal digits each: the key `mix cyfr.locus.runtime_key` derives from CYFR_LOCUS_RUNTIME_ROOT, and the same key as CYFR_LOCUS_BUILDS_KEY or CYFR_LOCUS_BACKENDS_KEY on the server).")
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
		v := named(d.name)
		*d.to = v.Default.(int)
		value, ok := text(d.name)
		if !ok {
			continue
		}
		n, err := strconv.Atoi(value)
		if len(value) > v.MaxLength || !wholePattern.MatchString(value) || err != nil || n < v.Min || n > v.Max {
			return Settings{}, fmt.Errorf("%s=%s must be a whole number of milliseconds from %d to %d.", d.name, quote(value), v.Min, v.Max)
		}
		*d.to = n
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
	s.LogLevel = or("LOCUS_LOG_LEVEL")
	if !slices.Contains(LogLevels, s.LogLevel) {
		return Settings{}, fmt.Errorf("LOCUS_LOG_LEVEL=%s is not a Logger level; use one of %s.", quote(s.LogLevel), strings.Join(LogLevels, ", "))
	}
	s.LogFormat = or("LOCUS_LOG_FORMAT")
	if !slices.Contains(LogFormats, s.LogFormat) {
		return Settings{}, fmt.Errorf("LOCUS_LOG_FORMAT=%s is not a log format; use %s.", quote(s.LogFormat), strings.Join(LogFormats, " or "))
	}
	return s, nil
}

// cleanAbsolute is whether dir is an absolute path with no dot segment,
// doubled slash or trailing slash.
func cleanAbsolute(dir string) bool {
	return filepath.IsAbs(dir) && filepath.Clean(dir) == dir
}

// quote is a refused value as its message shows it, in double quotes.
func quote(value string) string { return strconv.Quote(value) }
