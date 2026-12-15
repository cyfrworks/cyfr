// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package ref parses and validates the CLI's entry references,
// kind:namespace.name[:version]. The kind is one letter and its only
// spelling: r for a reagent, t for a tincture. s: is reserved for scrolls
// and refused until scrolls are entries. Prima.EntryRef is the
// grammar; tests/fixtures/entry_refs.json binds the two.
//
// ParseRef splits the kind at the first colon, the version at the last
// colon, and namespace from name at the last dot. Validate rejects @
// anywhere in a ref; personal namespaces are bare slugs and publisher
// namespaces may contain dots.
package ref

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// kindWords are the entry kinds, by letter, with the word a person reads.
var kindWords = map[string]string{
	"r": "reagent",
	"t": "tincture",
}

// KindWord is the word for an entry kind's letter, "" for no kind.
func KindWord(kind string) string {
	return kindWords[kind]
}

// personalSlugRegex matches GitHub-style bare slugs (personal + reserved).
// 1–39 chars, lowercase alphanumerics with single-hyphen separators.
// No leading/trailing/consecutive hyphens.
var personalSlugRegex = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)

// publisherLabelRegex matches a single DNS label per RFC 1035: 1–63 chars,
// lowercase alphanumeric + hyphens, cannot start or end with a hyphen.
var publisherLabelRegex = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

const (
	personalSlugMaxLen  = 39
	publisherSlugMaxLen = 253
	nameMaxLen          = 64
)

// nameRegex matches entry names (1–64 chars lowercase alphanumerics with
// hyphens, no leading/trailing hyphen).
var nameRegex = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?$`)
var singleCharNameRegex = regexp.MustCompile(`^[a-z0-9]$`)

// versionRegex matches semver with optional pre-release and build metadata.
// Strict semver (semver.org), byte-identical to Prima.EntryRef's
// @version_regex — the cross-language drift test pins the spelling.
var versionRegex = regexp.MustCompile(`^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(\.(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?(\+[0-9a-zA-Z-]+(\.[0-9a-zA-Z-]+)*)?$`)

// ParsedRef holds the decomposed parts of a reference.
type ParsedRef struct {
	Kind       string
	Namespace  string
	Name       string
	Version    string
	HasVersion bool
}

// ParseRef splits a reference into its parts: r:local.name:1.0.0,
// t:stripe.com.widget. HasVersion is false when the input contained no
// version segment.
//
// ParseRef does NOT validate — it's a pure shape extractor. For strict
// validation (a kind, reject '@', enforce the namespace shapes, check
// semver) call [Validate] on the result.
func ParseRef(s string) ParsedRef {
	s = strings.TrimSpace(s)
	if s == "" {
		return ParsedRef{}
	}

	var p ParsedRef

	// The kind is the segment before the FIRST colon, unless it holds a
	// dot: then the reference has no kind, and the colon is the version's.
	if idx := strings.Index(s, ":"); idx >= 0 && !strings.Contains(s[:idx], ".") {
		p.Kind = s[:idx]
		s = s[idx+1:]
	}

	// Remainder is "namespace.name[:version]" or "name[:version]".
	//
	// Use LAST ':' for the version split so a publisher like
	// "stripe.com.api:0.1.0-beta.1" doesn't split on the first colon and
	// mangle the prerelease. Then use LAST '.' for namespace/name so
	// multi-label publishers like "api.stripe.com.widget" pick namespace
	// "api.stripe.com" and name "widget".
	nsName := s
	if colonIdx := strings.LastIndex(s, ":"); colonIdx >= 0 {
		nsName = s[:colonIdx]
		version := s[colonIdx+1:]
		if version != "" {
			p.Version = version
			p.HasVersion = true
		}
	}

	if dotIdx := strings.LastIndex(nsName, "."); dotIdx >= 0 {
		p.Namespace = nsName[:dotIdx]
		p.Name = nsName[dotIdx+1:]
	} else {
		p.Name = nsName
	}

	return p
}

// kindless refuses a reference typed without its kind, naming the one it
// would be as a reagent's.
func kindless(rest string) error {
	return fmt.Errorf("a reference begins with its kind: r: for a reagent, t: for a tincture (r:%s)", rest)
}

// Validate enforces the same rules as Prima.EntryRef on cyfr. It
// returns nil on success or a descriptive error on failure. The first
// failure short-circuits the rest of the checks.
//
// Validation covers:
//   - The kind is r or t (s: is reserved for scrolls).
//   - A namespace and a name, each in its shape.
//   - No '@' anywhere in namespace, name, or version.
//   - Version (when present) is valid semver; leaving it out names every
//     version.
func Validate(p ParsedRef) error {
	switch {
	case p.Kind == "":
		return kindless(p.rest())
	case p.Kind == "s":
		return fmt.Errorf("s: is reserved for scrolls, which are not entries yet")
	case kindWords[p.Kind] == "" && versionRegex.MatchString(p.rest()):
		// A bare name and its version, "greeting:0.1.0".
		return kindless("local." + p.Kind + ":" + p.rest())
	case kindWords[p.Kind] == "":
		return fmt.Errorf("%s is not a kind: a reference begins with r: for a reagent or t: for a tincture (r:%s)", p.Kind, p.rest())
	case p.Namespace == "" || p.Name == "":
		return fmt.Errorf("a reference is kind:namespace.name[:version] (e.g. r:local.my-tool:1.0.0 or t:stripe.com.widget)")
	}

	// Reject @ in every segment; personal namespaces are bare slugs.
	for _, field := range []string{p.Namespace, p.Name, p.Version} {
		if strings.Contains(field, "@") {
			return fmt.Errorf(
				"invalid ref: '@' is not permitted (personal slugs are bare, " +
					"publishers use dots)")
		}
	}

	if err := ValidateNamespace(p.Namespace); err != nil {
		return err
	}

	if err := validateName(p.Name); err != nil {
		return err
	}

	if p.HasVersion {
		if p.Version == "latest" {
			return fmt.Errorf("'latest' is not a version: leave the version out instead (e.g. r:local.my-tool)")
		}
		if !versionRegex.MatchString(p.Version) {
			return fmt.Errorf("invalid version %q: must be semver (e.g. 1.2.3, 1.2.3-rc.1, 1.2.3+build)",
				p.Version)
		}
	}

	return nil
}

// ValidateNamespace checks that ns satisfies the three-shape model. Empty
// is NOT accepted — callers that want to permit a missing namespace (e.g.
// bare name refs like "widget") should skip calling this.
func ValidateNamespace(ns string) error {
	if ns == "" {
		return fmt.Errorf("namespace cannot be empty")
	}
	if strings.Contains(ns, "@") {
		return fmt.Errorf(
			"namespace must not contain '@' — personal slugs are bare (e.g. " +
				"'alice'); publishers require a dot (e.g. 'stripe.com')")
	}
	if strings.Contains(ns, ".") {
		return validatePublisherSlug(ns)
	}
	// Bare slug — personal and reserved share the same regex.
	return validatePersonalSlug(ns)
}

func validatePersonalSlug(ns string) error {
	if len(ns) > personalSlugMaxLen {
		return fmt.Errorf("personal namespace %q exceeds %d characters (GitHub-style)",
			ns, personalSlugMaxLen)
	}
	if !personalSlugRegex.MatchString(ns) {
		return fmt.Errorf(
			"personal namespace %q must match /^[a-z0-9]+(-[a-z0-9]+)*$/ "+
				"(lowercase letters, digits, single hyphens; no leading/trailing/"+
				"consecutive hyphens)", ns)
	}
	return nil
}

func validatePublisherSlug(ns string) error {
	switch {
	case len(ns) > publisherSlugMaxLen:
		return fmt.Errorf("publisher namespace must be at most %d characters (RFC 1035)",
			publisherSlugMaxLen)
	case strings.HasPrefix(ns, "."):
		return fmt.Errorf("publisher namespace %q must not have a leading dot", ns)
	case strings.HasSuffix(ns, "."):
		return fmt.Errorf("publisher namespace %q must not have a trailing dot", ns)
	case strings.Contains(ns, ".."):
		return fmt.Errorf("publisher namespace %q must not have empty labels", ns)
	case strings.Contains(ns, ":"):
		return fmt.Errorf("publisher namespace %q must not have a port suffix", ns)
	case ns == "localhost":
		return fmt.Errorf("'localhost' is not a valid publisher namespace")
	case looksLikeIPv4(ns):
		return fmt.Errorf("publisher namespace %q must not be an IP address (use a DNS hostname)",
			ns)
	}

	for _, label := range strings.Split(ns, ".") {
		if !publisherLabelRegex.MatchString(label) {
			return fmt.Errorf(
				"invalid publisher label %q in %q — must match RFC 1035 (1–63 "+
					"chars, lowercase alphanumeric + hyphens, no leading/trailing "+
					"hyphen). Use punycode for internationalized domains.",
				label, ns)
		}
	}
	return nil
}

func looksLikeIPv4(ns string) bool {
	parts := strings.Split(ns, ".")
	if len(parts) != 4 {
		return false
	}
	for _, p := range parts {
		if len(p) == 0 {
			return false
		}
		for _, c := range p {
			if c < '0' || c > '9' {
				return false
			}
		}
	}
	return true
}

func validateName(name string) error {
	n := len(name)
	switch {
	case n < 1:
		return fmt.Errorf("name cannot be empty")
	case n > nameMaxLen:
		return fmt.Errorf("name %q exceeds %d characters", name, nameMaxLen)
	case n == 1:
		if !singleCharNameRegex.MatchString(name) {
			return fmt.Errorf("name %q must be lowercase alphanumeric", name)
		}
	default:
		if !nameRegex.MatchString(name) {
			return fmt.Errorf(
				"name %q must be lowercase alphanumeric with hyphens, "+
					"cannot start or end with a hyphen", name)
		}
	}
	return nil
}

// CompareVersions uses semver precedence, ignoring build metadata.
// A valid version sorts above an invalid one; two invalid versions compare
// bytewise. Ordering matches the server's Compendium.Semver.compare/2.
func CompareVersions(a, b string) int {
	av, aok := parseSemver(a)
	bv, bok := parseSemver(b)
	switch {
	case aok && !bok:
		return 1
	case !aok && bok:
		return -1
	case !aok && !bok:
		return strings.Compare(a, b)
	}
	for i := 0; i < 3; i++ {
		if av.core[i] != bv.core[i] {
			if av.core[i] < bv.core[i] {
				return -1
			}
			return 1
		}
	}
	switch {
	case len(av.pre) == 0 && len(bv.pre) == 0:
		return 0
	case len(av.pre) == 0:
		return 1
	case len(bv.pre) == 0:
		return -1
	}
	max := len(av.pre)
	if len(bv.pre) > max {
		max = len(bv.pre)
	}
	for i := 0; i < max; i++ {
		if i >= len(av.pre) {
			return -1 // fewer identifiers ranks lower
		}
		if i >= len(bv.pre) {
			return 1
		}
		if c := comparePreIdent(av.pre[i], bv.pre[i]); c != 0 {
			return c
		}
	}
	return 0
}

type semverParts struct {
	core [3]int
	pre  []string
}

func parseSemver(s string) (semverParts, bool) {
	var v semverParts
	if !versionRegex.MatchString(s) {
		return v, false
	}
	if plus := strings.IndexByte(s, '+'); plus >= 0 {
		s = s[:plus]
	}
	core := s
	if dash := strings.IndexByte(s, '-'); dash >= 0 {
		core = s[:dash]
		v.pre = strings.Split(s[dash+1:], ".")
	}
	parts := strings.Split(core, ".")
	for i := 0; i < 3; i++ {
		n, err := strconv.Atoi(parts[i])
		if err != nil {
			return v, false
		}
		v.core[i] = n
	}
	return v, true
}

func comparePreIdent(a, b string) int {
	an, aerr := strconv.Atoi(a)
	bn, berr := strconv.Atoi(b)
	switch {
	case aerr == nil && berr == nil:
		if an < bn {
			return -1
		}
		if an > bn {
			return 1
		}
		return 0
	case aerr == nil:
		return -1 // numeric identifiers rank below alphanumeric
	case berr == nil:
		return 1
	default:
		return strings.Compare(a, b)
	}
}

// rest is the reference after its kind, as a person typed it, or under
// `local`, where an athanor's own entries are, when they named no publisher.
func (p ParsedRef) rest() string {
	namespace := p.Namespace
	if namespace == "" {
		namespace = "local"
	}
	s := namespace + "." + p.Name
	if p.HasVersion {
		s += ":" + p.Version
	}
	return s
}

// WithVersion is the reference pinned to version v.
func (p ParsedRef) WithVersion(v string) string {
	return p.Kind + ":" + p.Namespace + "." + p.Name + ":" + v
}
