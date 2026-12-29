// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"slices"
	"strings"
	"time"
)

// sign has the request be the key's, as AWS Signature Version 4 has one be
// (https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html):
// all that is said by it, and the digest of its body, so that the storage takes
// no other body for it. Its query is in order and spelled as it is signed.
func sign(request *http.Request, key Key, region, digest string, now time.Time) {
	const algorithm, service = "AWS4-HMAC-SHA256", "s3"
	at := now.UTC().Format("20060102T150405Z")
	day := at[:8]
	request.Header.Set("X-Amz-Date", at)
	request.Header.Set("X-Amz-Content-Sha256", digest)
	said := map[string]string{"host": request.URL.Host}
	for name, values := range request.Header {
		said[strings.ToLower(name)] = strings.TrimSpace(strings.Join(values, ","))
	}
	names := make([]string, 0, len(said))
	for name := range said {
		names = append(names, name)
	}
	slices.Sort(names)
	var headers strings.Builder
	for _, name := range names {
		headers.WriteString(name + ":" + said[name] + "\n")
	}
	signed := strings.Join(names, ";")
	whole := strings.Join([]string{request.Method, request.URL.EscapedPath(), request.URL.RawQuery, headers.String(), signed, digest}, "\n")
	of := sha256.Sum256([]byte(whole))
	scope := strings.Join([]string{day, region, service, "aws4_request"}, "/")
	text := strings.Join([]string{algorithm, at, scope, hex.EncodeToString(of[:])}, "\n")
	by := []byte("AWS4" + key.secret)
	for _, part := range []string{day, region, service, "aws4_request", text} {
		by = keyed(by, part)
	}
	request.Header.Set("Authorization", algorithm+" Credential="+key.ID+"/"+scope+",SignedHeaders="+signed+",Signature="+hex.EncodeToString(by))
}

func keyed(key []byte, text string) []byte {
	with := hmac.New(sha256.New, key)
	with.Write([]byte(text))
	return with.Sum(nil)
}
