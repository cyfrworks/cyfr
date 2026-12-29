// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"syscall"
	"time"
)

// Key is what an S3 storage knows this node by. It prints as nothing of
// itself.
type Key struct {
	ID     string
	secret string
}

// Format has no verb print the key.
func (Key) Format(to fmt.State, _ rune) { _, _ = io.WriteString(to, "[secret]") }

// The names a key's two halves have in its file.
const (
	keyID     = "AWS_ACCESS_KEY_ID"
	keySecret = "AWS_SECRET_ACCESS_KEY"
)

// ReadKey reads the key from the file at path, which is this user's alone: a
// line for each half, as AWS_ACCESS_KEY_ID=... is, and none for anything else.
func ReadKey(path string) (Key, error) {
	about, err := os.Stat(path)
	if err != nil {
		return Key{}, err
	}
	if of := about.Sys().(*syscall.Stat_t).Uid; !about.Mode().IsRegular() || about.Mode().Perm()&0o077 != 0 || int(of) != os.Geteuid() {
		return Key{}, fmt.Errorf("%s is to be this user's alone to read (0600), since a key is in it", path)
	}
	text, err := os.ReadFile(path)
	if err != nil {
		return Key{}, err
	}
	defer clear(text)
	halves := map[string]string{}
	for line := range strings.Lines(string(text)) {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' {
			continue
		}
		name, value, _ := strings.Cut(line, "=")
		if _, twice := halves[name]; twice || value == "" || name != keyID && name != keySecret {
			// What the line has is not said: it may be the key.
			return Key{}, fmt.Errorf("%s has a line for %s and one for %s, each once, and nothing else", path, keyID, keySecret)
		}
		halves[name] = value
	}
	if len(halves) != 2 {
		return Key{}, fmt.Errorf("%s has no line for %s or none for %s", path, keyID, keySecret)
	}
	return Key{halves[keyID], halves[keySecret]}, nil
}

// S3 is a bucket of an S3 storage.
type S3 struct {
	Bucket, Region string
	// Endpoint is the storage's address, or empty for AWS's own of the region.
	// One that is named has the bucket in the path and not in the host.
	Endpoint string
	Key      Key
	// Client asks it, and is made where there is none.
	Client *http.Client
	// Now is the time, by which each request is signed.
	Now func() time.Time
}

// NewClient is one that goes nowhere but where it is sent, and has no more
// connections than a node needs.
func NewClient() *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			ForceAttemptHTTP2: true, MaxIdleConnsPerHost: 32, IdleConnTimeout: 90 * time.Second, TLSHandshakeTimeout: 10 * time.Second,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (s *S3) address(key string, query url.Values) string {
	base := "https://" + s.Bucket + ".s3." + s.Region + ".amazonaws.com/"
	if s.Endpoint != "" {
		base = s.Endpoint + "/" + s.Bucket + "/"
	}
	if len(query) > 0 {
		// A space is spelled as it is signed.
		return base + key + "?" + strings.ReplaceAll(query.Encode(), "+", "%20")
	}
	return base + key
}

// nothing is the digest of no bytes.
var nothing = hex.EncodeToString(sha256.New().Sum(nil))

// ask asks once, and never again by itself: whoever asked may, and knows then
// that it did. The answer's body is to be closed.
func (s *S3) ask(ctx context.Context, method, address string, header http.Header, body *Body) (*http.Response, error) {
	var reads io.Reader
	digest, size := nothing, int64(0)
	if body != nil {
		reads, digest, size = body, body.Digest, body.Size
	}
	if size == 0 {
		reads = nil // Which is not sent as one of no known length.
	}
	request, err := http.NewRequestWithContext(ctx, method, address, reads)
	if err != nil {
		return nil, err
	}
	request.ContentLength = size
	for name, values := range header {
		request.Header[name] = values
	}
	sign(request, s.Key, s.Region, digest, s.Now())
	return s.Client.Do(request)
}

// came is what a status says of what was asked. A write that met another at
// the same moment (409) is not done.
func came(method string, status int) Is {
	switch {
	case status == http.StatusOK || status == http.StatusNoContent:
		return Done
	case status == http.StatusNotFound && method == http.MethodDelete:
		return Done
	case status == http.StatusNotFound:
		return Missing
	case method == http.MethodPut && (status == http.StatusPreconditionFailed || status == http.StatusConflict):
		return Unmet
	case status >= 400 && status < 500 && status != http.StatusRequestTimeout && status != http.StatusTooManyRequests:
		return Refused
	}
	return Unknown
}

// mostSaid is how much is read of an answer that is not what was asked for, so
// that its connection may be used again.
const mostSaid = 64 << 10

// leaves is done with an answer.
func leaves(answer *http.Response) {
	_, _ = io.CopyN(io.Discard, answer.Body, mostSaid)
	_ = answer.Body.Close()
}

func (s *S3) Get(ctx context.Context, key string) (Is, string, io.ReadCloser, int64) {
	answer, err := s.ask(ctx, http.MethodGet, s.address(key, nil), nil, nil)
	if err != nil {
		return Unknown, "", nil, 0
	}
	is, version := came(http.MethodGet, answer.StatusCode), answer.Header.Get("ETag")
	if is == Done && (version == "" || answer.ContentLength < 0) {
		is = Unknown
	}
	if is != Done {
		leaves(answer)
		return is, "", nil, 0
	}
	return is, version, answer.Body, answer.ContentLength
}

func (s *S3) Put(ctx context.Context, key string, body Body, when If) (Is, string) {
	header := http.Header{}
	switch {
	case when.Absent:
		header.Set("If-None-Match", "*")
	case when.Is != "":
		header.Set("If-Match", when.Is)
	}
	answer, err := s.ask(ctx, http.MethodPut, s.address(key, nil), header, &body)
	if err != nil {
		return Unknown, ""
	}
	defer leaves(answer)
	is, version := came(http.MethodPut, answer.StatusCode), answer.Header.Get("ETag")
	if is == Done && version == "" {
		return Unknown, ""
	}
	if is != Done {
		version = ""
	}
	return is, version
}

func (s *S3) Delete(ctx context.Context, key string) Is {
	answer, err := s.ask(ctx, http.MethodDelete, s.address(key, nil), nil, nil)
	if err != nil {
		return Unknown
	}
	defer leaves(answer)
	return came(http.MethodDelete, answer.StatusCode)
}

// mostListed is how long a page of keys may be as S3 writes one.
const mostListed = 8 << 20

func (s *S3) List(ctx context.Context, under, after string) (Is, []Listed, bool) {
	query := url.Values{"list-type": {"2"}, "prefix": {under}}
	if after != "" {
		query.Set("start-after", after)
	}
	answer, err := s.ask(ctx, http.MethodGet, s.address("", query), nil, nil)
	if err != nil {
		return Unknown, nil, false
	}
	defer leaves(answer)
	if is := came(http.MethodGet, answer.StatusCode); is != Done {
		return is, nil, false
	}
	var page struct {
		XMLName  xml.Name `xml:"ListBucketResult"`
		Contents []struct {
			Key          string
			LastModified time.Time
		}
		IsTruncated bool
	}
	if err := xml.NewDecoder(io.LimitReader(answer.Body, mostListed)).Decode(&page); err != nil {
		return Unknown, nil, false
	}
	// By the storage's own clock, whatever this machine's says.
	now, err := http.ParseTime(answer.Header.Get("Date"))
	if err != nil {
		return Unknown, nil, false
	}
	listed := make([]Listed, 0, len(page.Contents))
	for _, one := range page.Contents {
		listed = append(listed, Listed{one.Key, max(now.Sub(one.LastModified), 0)})
	}
	return Done, listed, page.IsTruncated
}
