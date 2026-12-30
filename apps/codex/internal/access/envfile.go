// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// composeKey is the first name, in byte order, of the disallowed COMPOSE_*
// settings .env names (every COMPOSE_* key except COMPOSE_PROJECT_NAME), which
// Docker Compose would read to choose the stack's files or profiles, or "".
// refusal is the refusal of a .env no cyfr command reads: one that sets a
// disallowed COMPOSE_* variable, an invalid or interpolated
// COMPOSE_PROJECT_NAME, then one whose proxy trust is not its own word.
func (d *dotenv) refusal() *Refusal {
	if key := d.composeKey(); key != "" {
		return Refuse("compose_env_refused", map[string]string{"key": key})
	}
	if d.invalidProjectName() {
		return Refuse("compose_env_refused", map[string]string{"key": ProjectNameVar, "why": "invalid"})
	}
	if key := d.interpolatedTrust(); key != "" {
		return Refuse("access_trust_interpolated", map[string]string{"key": key})
	}
	return nil
}

// interpolatedTrust is the first trust key, in byte order, whose value .env
// takes from elsewhere: a bare name, inherited from the environment, or a
// value outside single quotes holding a `$`, which compose interpolates
// from the caller's environment before .env. The proxy trust is .env's
// own word alone, so its keys take literal values only.
func (d *dotenv) interpolatedTrust() string {
	for _, key := range trustKeys {
		for _, st := range d.statements {
			if st.key == key && (st.inherit || st.quote != '\'' && strings.Contains(st.text, "$")) {
				return key
			}
		}
	}
	return ""
}

func (d *dotenv) composeKey() string {
	var keys []string
	for _, st := range d.statements {
		if strings.HasPrefix(st.key, "COMPOSE_") && st.key != ProjectNameVar {
			keys = append(keys, st.key)
		}
	}
	slices.Sort(keys)
	if len(keys) == 0 {
		return ""
	}
	return keys[0]
}

// invalidProjectName reports whether .env names COMPOSE_PROJECT_NAME in a form
// cyfr refuses: a bare name inherited from the environment, a value outside
// single quotes containing `$`, or a non-empty value that is not a valid
// Docker Compose project name.
func (d *dotenv) invalidProjectName() bool {
	seen := false
	for _, st := range d.statements {
		if st.key != ProjectNameVar {
			continue
		}
		seen = true
		if st.inherit || (st.quote != '\'' && strings.Contains(st.text, "$")) {
			return true
		}
	}
	if !seen {
		return false
	}
	v := d.env[ProjectNameVar]
	return v != "" && !ValidProjectName(v)
}

// headKeys are the access settings .env holds for a head, the ones a switch
// writes; envKeys (derive.go) derives their values.
func headKeys() []string {
	keys := make([]string, len(envKeys))
	for i, k := range envKeys {
		keys[i] = k.name
	}
	return keys
}

// keysOf are the values head h writes for every head key, "" for one it
// removes.
func keysOf(h Head) map[string]string {
	m := map[string]string{}
	for _, k := range envKeys {
		m[k.name] = k.value(h)
	}
	return m
}

// keys are the settings a switch to d writes, each its value or "" for
// one it removes: its head's keys, and the trust in a proxy's forwarded
// headers only when d states one, so a switch that states none leaves
// .env's trust as it is written, before, during and after.
func (d Derivation) keys() map[string]string {
	m := keysOf(d.Head)
	maps.Copy(m, d.Trust)
	return m
}

// changesTrust reports whether d states a trust other than the one .env
// holds (held).
func (d Derivation) changesTrust(held map[string]string) bool {
	for key, value := range d.Trust {
		if held[key] != value {
			return true
		}
	}
	return false
}

// heldKeys are the values .env holds now for each of keys, "" for one it
// does not assign.
func (d *dotenv) heldKeys(keys []string) map[string]string {
	values := d.values()
	m := map[string]string{}
	for _, key := range keys {
		m[key] = values[key]
	}
	return m
}

// statementsOf are the statements of key, in order.
func (d *dotenv) statementsOf(key string) []statement {
	return slices.DeleteFunc(slices.Clone(d.statements), func(st statement) bool { return st.key != key })
}

// headEdit is the edit that gives .env the keys want names, each its
// value or "" for none: a key whose value is already that is left as it
// is written, so its spelling stays; a changed key is set; a key want
// gives "" is unset. A key want does not name is left alone.
func (d *dotenv) headEdit(want map[string]string) (set map[string]string, unset []string) {
	keys := slices.Sorted(maps.Keys(want))
	held := d.heldKeys(keys)
	set = map[string]string{}
	for _, key := range keys {
		value := want[key]
		mine := d.statementsOf(key)
		inherits := slices.ContainsFunc(mine, func(st statement) bool { return st.inherit })
		switch {
		case held[key] == value && !inherits && (value == "" || len(mine) > 0):
		case value == "":
			unset = append(unset, key)
		default:
			set[key] = value
		}
	}
	return set, unset
}

// editHeadKeys is text, a .env file, with the head keys want names
// (headEdit), every other line as it was.
func editHeadKeys(text []byte, want map[string]string) ([]byte, error) {
	d, err := readDotenv(text, composeEnv)
	if err != nil {
		return nil, err
	}
	set, unset := d.headEdit(want)
	return d.edit(set, unset)
}

// EditEnv is text, a .env file, with every key of set assigned its value
// and every key of unset assigned none, read with the grammar compose
// reads .env with (readDotenv): a set key's last statement is rewritten
// and its earlier ones removed, a key it lacks is appended at the end;
// an unset key loses every statement, a bare name included. Every other
// line, a quoted value's lines across several included, is kept byte for
// byte. A value is written as compose reads it back byte for byte
// (envLine), or refused. A file compose cannot read, or one whose other
// statements the edit would change (two on one line, a bare name at its
// very end), is refused naming the line (compose_env_refused), and
// nothing is written.
func EditEnv(text []byte, set map[string]string, unset []string) ([]byte, error) {
	out, err := editEnv(text, set, unset)
	return out, redactorFor(text, nil).err(err)
}

func editEnv(text []byte, set map[string]string, unset []string) ([]byte, error) {
	d, err := readDotenv(text, composeEnv)
	if err != nil {
		return nil, err
	}
	return d.edit(set, unset)
}

func (d *dotenv) edit(set map[string]string, unset []string) ([]byte, error) {
	drop := map[int]bool{}
	rewrite := map[int]string{}
	var appended []string
	for _, key := range slices.Sorted(maps.Keys(set)) {
		line, err := envLine(key, set[key])
		if err != nil {
			return nil, err
		}
		mine := d.statementsOf(key)
		if len(mine) == 0 {
			appended = append(appended, line)
			continue
		}
		for i, st := range mine {
			first, last := d.span(st)
			for n := first; n <= last; n++ {
				drop[n] = true
			}
			if i == len(mine)-1 {
				delete(drop, first)
				rewrite[first] = line
			}
		}
	}
	for _, key := range unset {
		if _, ok := set[key]; ok {
			continue
		}
		for _, st := range d.statementsOf(key) {
			first, last := d.span(st)
			for n := first; n <= last; n++ {
				drop[n] = true
			}
		}
	}
	// A line the edit changes holds one statement alone: another would
	// change with it.
	owners := map[int]int{}
	for _, st := range d.statements {
		first, last := d.span(st)
		for n := first; n <= last; n++ {
			owners[n]++
		}
	}
	for n := range len(d.lines) {
		if (drop[n] || rewrite[n] != "") && owners[n] > 1 {
			return nil, Refuse("compose_env_refused", map[string]string{"line": strconv.Itoa(n + 1)})
		}
	}
	var out []string
	for i, line := range d.lines {
		switch {
		case rewrite[i] != "":
			out = append(out, rewrite[i])
		case !drop[i]:
			out = append(out, line)
		}
	}
	if len(appended) > 0 {
		if n := len(out); n > 0 && out[n-1] == "" {
			out = append(slices.Concat(out[:n-1], appended), "")
		} else if n == 0 || n == 1 && out[0] == "" {
			out = append(appended, "")
		} else {
			out = append(slices.Concat(out, appended), "")
		}
	}
	text := []byte(strings.Join(out, "\n"))
	// The edit reads back as compose reads it with exactly the change
	// asked for, every other statement as it was, or nothing is written.
	names := map[string]bool{}
	for k := range set {
		names[k] = true
	}
	for _, k := range unset {
		names[k] = true
	}
	after, perr := parseDotenv(text, composeEnv)
	if at, ok := sameStatements(d.statements, after.statements, names); !ok {
		return nil, d.lineRefusal(at)
	}
	if perr != nil {
		return nil, d.lineRefusal(d.counterpart(after, perr.at, names))
	}
	for k := range names {
		want, isSet := set[k]
		got, has := after.env[k]
		mine := after.statementsOf(k)
		switch {
		case isSet && (!has || got != want || len(mine) != 1):
			return nil, unwritable(k)
		case !isSet && len(mine) != 0:
			at := d.lastStart()
			if before := d.statementsOf(k); len(before) > 0 {
				at = before[0].start
			}
			return nil, d.lineRefusal(at)
		}
	}
	return text, nil
}

// counterpart is the offset in d of the statement an edit of it, after,
// holds at offset at, the statements of names aside: the edited file
// reads them in the same order. A statement d has no counterpart of is
// said by d's last.
func (d *dotenv) counterpart(after *dotenv, at int, names map[string]bool) int {
	n := 0
	for _, st := range after.statements {
		if st.start == at {
			if names[st.key] {
				break
			}
			for _, mine := range d.statements {
				if names[mine.key] {
					continue
				}
				if n == 0 {
					return mine.start
				}
				n--
			}
			break
		}
		if !names[st.key] {
			n++
		}
	}
	return d.lastStart()
}

// lastStart is the offset of the file's last statement, 0 for none.
func (d *dotenv) lastStart() int {
	if len(d.statements) == 0 {
		return 0
	}
	return d.statements[len(d.statements)-1].start
}

// EditEnvFile applies EditEnv to the .env file at path (the file a link
// there names), none read as empty, and writes the result durably,
// keeping the file's mode: 0600 for a new one.
func EditEnvFile(path string, set map[string]string, unset []string) error {
	if target, err := filepath.EvalSymlinks(path); err == nil {
		path = target
	}
	data, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return redactorFor(data, nil).err(err)
	}
	mode := os.FileMode(0o600)
	if info, err := os.Stat(path); err == nil {
		mode = info.Mode().Perm()
	}
	out, err := editEnv(data, set, unset)
	if err == nil {
		err = writeDurable(path, out, mode, nil)
	}
	return redactorFor(data, nil).err(err)
}

// readEnv reads the project's .env, nil when there is none, and refuses
// one compose cannot read (compose_env_refused naming the line) or one
// that names a COMPOSE_* setting.
func (e *Engine) readEnv() (*dotenv, error) {
	data, err := os.ReadFile(e.envPath())
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	d, err := readDotenv(data, composeEnv)
	if err != nil {
		return nil, err
	}
	if ref := d.refusal(); ref != nil {
		return nil, ref
	}
	return d, nil
}

func (e *Engine) envPath() string { return e.dir + string(os.PathSeparator) + ".env" }

// envMode is the mode .env is written back with: its own, else 0600.
func (e *Engine) envMode() os.FileMode {
	if info, err := os.Stat(e.envPath()); err == nil {
		return info.Mode().Perm()
	}
	return 0o600
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// ReadEnvValues reads the .env file at path as Docker Compose reads one
// (readDotenv): every name it assigns and its value,
// interpolated from this process's environment as compose run by cyfr
// interpolates it, the last statement of a name winning; a bare name
// takes its value from the environment, and is absent when that holds
// none. A file compose cannot read is refused naming the line.
func ReadEnvValues(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, redactorFor(nil, nil).err(err)
	}
	return EnvValues(data)
}

// EnvLines answers, for each name text assigns, the line, counted from 1,
// each of its statements starts on, in order, read as ReadEnvValues reads
// the file.
func EnvLines(text []byte) (map[string][]int, error) {
	d, err := readDotenv(text, composeEnv)
	if err != nil {
		return nil, redactorFor(text, nil).err(err)
	}
	lines := map[string][]int{}
	for _, st := range d.statements {
		lines[st.key] = append(lines[st.key], d.lineOf(st.start))
	}
	return lines, nil
}

// EnvValues reads text, a .env file's bytes, as ReadEnvValues reads the
// file: a commented line assigns nothing.
func EnvValues(text []byte) (map[string]string, error) {
	d, err := readDotenv(text, composeEnv)
	if err != nil {
		return nil, redactorFor(text, nil).err(err)
	}
	return d.values(), nil
}

// exampleAssignment is an optional setting documented as a commented assignment.
var exampleAssignment = regexp.MustCompile(`^[ \t]*#[ \t]*((?:export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*=.*)$`)

// EnvExample reads the defaults and optional assignments a scaffold declares.
// Lines within a multiline value cannot declare an optional setting.
func EnvExample(text []byte) (defaults, optional map[string]string, err error) {
	empty := func(string) (string, bool) { return "", false }
	d, err := readDotenv(text, empty)
	if err != nil {
		return nil, nil, redactorFor(text, nil).err(err)
	}
	d.lines[0] = strings.TrimPrefix(d.lines[0], utf8BOM)
	optional = map[string]string{}
	readComments := func(lines []string) {
		for _, line := range lines {
			m := exampleAssignment.FindStringSubmatch(line)
			if m == nil {
				continue
			}
			statements, err := scanDotenv(m[1], false, nil)
			if err != nil || len(statements) != 1 {
				continue
			}
			key := statements[0].key
			optional[key] = ""
			if d, err := readDotenv([]byte(m[1]), empty); err == nil {
				optional[key] = d.env[key]
			}
		}
	}
	next := 0
	for _, st := range d.statements {
		if st.inherit {
			optional[st.key] = ""
		}
		first, last := d.span(st)
		if first >= next {
			readComments(d.lines[next:first])
		}
		next = max(next, last+1)
	}
	readComments(d.lines[next:])
	return d.values(), optional, nil
}

// CheckEnvFile answers the refusal the engine makes of the .env file at
// path before anything starts, nil for a coherent home's: a file compose
// cannot read (compose_env_refused naming the line), a COMPOSE_* setting
// in any form (compose_env_refused, the first in byte order), then the
// boot's refusal of the head it holds, as a release reads its own .env.
func CheckEnvFile(path string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return redactorFor(nil, nil).err(err)
	}
	return CheckUpdateEnv(data, nil)
}

// CheckUpdateEnv validates .env before switching releases. The caller supplies
// only names the verified scaffolds show are retired and the switch removes.
func CheckUpdateEnv(data []byte, retired []string) error {
	return redactorFor(data, nil).err(checkEnv(data, retired))
}

func checkEnv(data []byte, retired []string) error {
	d, err := readDotenv(data, composeEnv)
	if err != nil {
		return err
	}
	if ref := d.refusal(); ref != nil {
		return ref
	}
	_, err = headOf(d.values(), d.singleAssignments(retired)...)
	return err
}

// singleAssignments limits retirement to names the update can edit. It
// leaves duplicate assignments to the person who wrote them.
func (d *dotenv) singleAssignments(names []string) []string {
	if d == nil || len(names) == 0 {
		return nil
	}
	counts := map[string]int{}
	for _, st := range d.statements {
		counts[st.key]++
	}
	var single []string
	for _, name := range names {
		if counts[name] == 1 {
			single = append(single, name)
		}
	}
	return single
}

// ReadProjectAlone is one reading of dir's .env from that file alone: its
// values, the head they name (headOf) and the server's private address.
// Unlike
// ReadEnvValues and Engine.Head, which read as compose does under this
// process's environment, no value is taken or interpolated from the
// environment, so whoever started this process sets nothing of what is
// read, and a folder with no .env is refused (fs.ErrNotExist).
func ReadProjectAlone(dir string) (map[string]string, Head, string, error) {
	data, err := os.ReadFile(filepath.Join(dir, ".env"))
	if err != nil {
		return nil, Head{}, "", redactorFor(nil, nil).err(err)
	}
	refused := redactorFor(data, nil)
	d, err := readDotenv(data, func(string) (string, bool) { return "", false })
	if err != nil {
		return nil, Head{}, "", refused.err(err)
	}
	if ref := d.refusal(); ref != nil {
		return nil, Head{}, "", ref
	}
	values := d.values()
	head, err := headOf(values)
	if err != nil {
		return nil, Head{}, "", refused.err(err)
	}
	return values, head, privateAddress(head.Port), nil
}
