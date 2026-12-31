// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package pathsafety is Prima.PathSafety's relative-path contract in Go
// (Prima.PathSafety.validate_relative_path/1), which the builds wire holds
// every source and output path to. Prima's module is the one definition;
// contracts/vectors/locus_builds.json's paths hold this package to it.
//
// A path is refused, in this order:
//   - AbsolutePath: it begins with "/";
//   - then, split on "/" with its empty segments dropped (so "a//b" and
//     "a/" read as "a/b" and "a"): TooDeep past MaxDepth segments, TooLong
//     past MaxPathBytes bytes joined by single slashes;
//   - then each segment in turn: DotSegment for "." or "..", NullBytes for
//     a NUL byte, Backslash for "\", EncodedDots when the segment decoded
//     until it no longer changes is "." or ".." or holds ".." between
//     separators, SegmentTooLong past MaxSegmentBytes bytes.
//
// The empty path is safe. Nothing is normalised: the path is validated
// as its bytes are.
package pathsafety

import "strings"

const (
	// MaxSegmentBytes is the most bytes one segment holds.
	MaxSegmentBytes = 240
	// MaxDepth is the most segments a path holds.
	MaxDepth = 32
	// MaxPathBytes is the most bytes a path's segments joined by single
	// slashes hold.
	MaxPathBytes = 1024
)

// Refusal is why a path is refused: Prima.PathSafety's refusal, by its
// atom's name.
type Refusal string

const (
	AbsolutePath   Refusal = "absolute_path"
	TooDeep        Refusal = "too_deep"
	TooLong        Refusal = "too_long"
	DotSegment     Refusal = "dot_segment"
	NullBytes      Refusal = "null_bytes"
	Backslash      Refusal = "backslash"
	EncodedDots    Refusal = "encoded_dots"
	SegmentTooLong Refusal = "segment_too_long"
)

// RelativePath is why path is not a safe relative path, or "" for one
// that is.
func RelativePath(path string) Refusal {
	if strings.HasPrefix(path, "/") {
		return AbsolutePath
	}
	var segments []string
	total := 0
	for _, s := range strings.Split(path, "/") {
		if s != "" {
			segments = append(segments, s)
			total += len(s)
		}
	}
	if len(segments) > 0 {
		total += len(segments) - 1
	}
	switch {
	case len(segments) > MaxDepth:
		return TooDeep
	case total > MaxPathBytes:
		return TooLong
	}
	for _, s := range segments {
		if r := segment(s); r != "" {
			return r
		}
	}
	return ""
}

func segment(s string) Refusal {
	switch {
	case s == "." || s == "..":
		return DotSegment
	case strings.Contains(s, "\x00"):
		return NullBytes
	case strings.Contains(s, `\`):
		return Backslash
	}
	if d := decoded(s); d == "." || traverses(d) {
		return EncodedDots
	}
	if len(s) > MaxSegmentBytes {
		return SegmentTooLong
	}
	return ""
}

// decoded is s percent-decoded again and again until a pass changes
// nothing, as Prima decodes it with URI.decode/1: "%" and two hexadecimal
// digits, in either case, is that byte, and a "%" without them is kept as
// it is and the scan goes on after it.
func decoded(s string) string {
	for {
		d := decodeOnce(s)
		if d == s {
			return s
		}
		s = d
	}
}

func decodeOnce(s string) string {
	if !strings.Contains(s, "%") {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '%' && i+2 < len(s) {
			if hi, ok := hexDigit(s[i+1]); ok {
				if lo, ok := hexDigit(s[i+2]); ok {
					b.WriteByte(hi<<4 | lo)
					i += 2
					continue
				}
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func hexDigit(c byte) (byte, bool) {
	switch {
	case c >= '0' && c <= '9':
		return c - '0', true
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10, true
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

// traverses is whether d holds ".." with a separator ("/" or "\") or d's
// start before it, and a separator or d's end after it, as Prima's
// pattern (^|[\/\\])\.\.($|[\/\\]) matches. That pattern is PCRE's, whose
// $ also matches before a newline that ends d, so a ".." followed by d's
// one last "\n" traverses too: Go's $ would not match there, so that end
// is a check of its own. It is a refusal, the safe side of the two.
func traverses(d string) bool {
	separator := func(c byte) bool { return c == '/' || c == '\\' }
	for i := 0; i+1 < len(d); i++ {
		if d[i] != '.' || d[i+1] != '.' {
			continue
		}
		before := i == 0 || separator(d[i-1])
		after := i+2 == len(d) || separator(d[i+2]) || (i+3 == len(d) && d[i+2] == '\n')
		if before && after {
			return true
		}
	}
	return false
}
