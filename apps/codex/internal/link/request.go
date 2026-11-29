// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
)

// requestPrefix opens an installation's request to be let onto a
// server's device list: cyfr-join/1/ and its tunnel public key in 64
// lowercase hexadecimal digits.
const requestPrefix = "cyfr-join/1/"

// joinLabel is what an installation's code and check are the digest of,
// before its key's 32 bytes.
const joinLabel = "cyfr join v1"

// Request is the request an installation shows, as text and as a QR
// code, to be let onto a server's device list by its tunnel public key.
func Request(p Public) string { return requestPrefix + p.String() }

// ParseRequest reads a request as Request writes it, with no space
// around it, and answers the key it names.
func ParseRequest(text string) (Public, bool) {
	key, ok := strings.CutPrefix(text, requestPrefix)
	if !ok {
		return Public{}, false
	}
	return ParsePublic(key)
}

// Code is the code and check an installation shows beside its request:
// the first 16 and the next 8 lowercase hexadecimal digits of SHA-256 of
// "cyfr join v1" and the key's 32 bytes. A person who can only type
// enters the code; the check is what they compare.
func Code(p Public) (code, check string) {
	sum := sha256.Sum256(append([]byte(joinLabel), p[:]...))
	digits := hex.EncodeToString(sum[:])
	return digits[:16], digits[16:24]
}
