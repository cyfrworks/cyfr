// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package replicatest is an S3 storage for a test, spoken to over HTTP as any
// is. It takes only what is signed by its key, reads the signature by its own
// reckoning of how one is made, holds a body to its digest and a write to its
// condition, and can be one that does not.
package replicatest

import (
	"cmp"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// The one bucket there is, and the key to it.
const (
	Name   = "cyfr-homes"
	Region = "eu-test-1"
	KeyID  = "AKIDTEST"
	Secret = "a/secret+of=tests"
)

// Bucket is the storage.
type Bucket struct {
	// URL is its endpoint.
	URL string

	mu      sync.Mutex
	page    int
	objects map[string]object
	// had is every version there was of each key.
	had     map[string]bool
	breaks  func(*http.Request) int
	ignores string
	loses   func(key string, text []byte) bool
	sees    func(key string, text []byte)
}

// pages is how many keys are listed at once, unless a test says another number: more than nodes say
// about one thing, as is so of S3's thousand.
const pages = 12

type object struct {
	text []byte
	etag string
	at   time.Time
}

// New is an empty one, gone after the test.
func New(t testing.TB) *Bucket {
	b := &Bucket{page: pages, objects: map[string]object{}, had: map[string]bool{}}
	server := httptest.NewServer(b)
	t.Cleanup(server.Close)
	b.URL = server.URL
	return b
}

// Lists has as many keys be listed at once.
func (b *Bucket) Lists(page int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.page = page
}

// Breaks has each request from now on be answered with a status of breaks' own,
// where that is not 0, before the storage has done anything: it may take its
// time. With nil none is.
func (b *Bucket) Breaks(breaks func(*http.Request) int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.breaks = breaks
}

// Loses has each write of which loses says so be done, and be answered as one
// that nobody knows of. With nil none is.
func (b *Bucket) Loses(loses func(key string, text []byte) bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.loses = loses
}

// Sees has sees be told of each write that is done, in their order.
func (b *Bucket) Sees(sees func(key string, text []byte)) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.sees = sees
}

// AnyVersion is a storage that takes a write in the place of a version there
// ever was, and not of the one that is there alone.
const AnyVersion = "any version"

// Ignores has the storage not hold a write to the one condition: If-Match,
// If-None-Match or AnyVersion, or with nothing hold each to all.
func (b *Bucket) Ignores(condition string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.ignores = condition
}

// KeyFile is the text of the file that a node reads its key from.
func KeyFile() string {
	return "# of a test\nAWS_ACCESS_KEY_ID=" + KeyID + "\nAWS_SECRET_ACCESS_KEY=" + Secret + "\n"
}

// Keys are all there are, in their order.
func (b *Bucket) Keys() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	keys := make([]string, 0, len(b.objects))
	for key := range b.objects {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	return keys
}

// Get is what is at the key, or nothing.
func (b *Bucket) Get(key string) []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.objects[key].text
}

// Put puts something there without anybody's key, and is its ETag.
func (b *Bucket) Put(key string, text []byte) string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.puts(key, text)
}

// puts is Put, with mu.
func (b *Bucket) puts(key string, text []byte) string {
	// As S3 has one of the same bytes be the same.
	of := sha256.Sum256(text)
	etag := `"` + hex.EncodeToString(of[:16]) + `"`
	b.objects[key] = object{text, etag, time.Now()}
	b.had[key+etag] = true
	return etag
}

func (b *Bucket) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	b.mu.Lock()
	breaks := b.breaks
	b.mu.Unlock()
	if breaks != nil {
		if status := breaks(r); status != 0 {
			w.WriteHeader(status)
			return
		}
	}
	body, err := io.ReadAll(r.Body)
	if err != nil {
		return
	}
	of := sha256.Sum256(body)
	digest := r.Header.Get("X-Amz-Content-Sha256")
	key, in := strings.CutPrefix(r.URL.Path, "/"+Name+"/")
	switch {
	case !in:
		w.WriteHeader(http.StatusNotFound)
		return
	case !signed(r):
		w.WriteHeader(http.StatusForbidden)
		return
	case digest != hex.EncodeToString(of[:]):
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	switch {
	case r.Method == http.MethodGet && key == "":
		b.list(w, r.URL.Query())
	case r.Method == http.MethodGet:
		b.mu.Lock()
		one, there := b.objects[key]
		b.mu.Unlock()
		if !there {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("ETag", one.etag)
		w.Header().Set("Content-Length", fmt.Sprint(len(one.text)))
		_, _ = w.Write(one.text)
	case r.Method == http.MethodPut:
		b.put(w, r, key, body)
	case r.Method == http.MethodDelete:
		b.mu.Lock()
		delete(b.objects, key)
		b.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func (b *Bucket) put(w http.ResponseWriter, r *http.Request, key string, body []byte) {
	// One write is through before the next is looked at.
	b.mu.Lock()
	one, there := b.objects[key]
	status := 0
	if match := r.Header.Get("If-Match"); match != "" && b.ignores != "If-Match" {
		if !there {
			status = http.StatusNotFound
		} else if one.etag != match && (b.ignores != AnyVersion || !b.had[key+match]) {
			status = http.StatusPreconditionFailed
		}
	}
	if none := r.Header.Get("If-None-Match"); none != "" && b.ignores != "If-None-Match" {
		if none != "*" {
			status = http.StatusNotImplemented
		} else if there {
			status = http.StatusPreconditionFailed
		}
	}
	if status != 0 {
		b.mu.Unlock()
		w.WriteHeader(status)
		return
	}
	etag := b.puts(key, body)
	if b.sees != nil {
		b.sees(key, body)
	}
	lost := b.loses != nil && b.loses(key, body)
	b.mu.Unlock()
	if lost {
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	w.Header().Set("ETag", etag)
}

func (b *Bucket) list(w http.ResponseWriter, query url.Values) {
	type listed struct {
		Key          string
		LastModified string
	}
	var listing struct {
		XMLName     xml.Name `xml:"http://s3.amazonaws.com/doc/2006-03-01/ ListBucketResult"`
		Name        string
		Contents    []listed
		IsTruncated bool
	}
	listing.Name = Name
	if query.Get("list-type") != "2" {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	b.mu.Lock()
	page := b.page
	b.mu.Unlock()
	for _, key := range b.Keys() {
		if !strings.HasPrefix(key, query.Get("prefix")) || key <= query.Get("start-after") {
			continue
		}
		if listing.IsTruncated = len(listing.Contents) == page; listing.IsTruncated {
			break
		}
		b.mu.Lock()
		at := b.objects[key].at
		b.mu.Unlock()
		listing.Contents = append(listing.Contents, listed{key, at.UTC().Format("2006-01-02T15:04:05.000Z")})
	}
	_, _ = io.WriteString(w, xml.Header)
	_ = xml.NewEncoder(w).Encode(listing)
}

// Age has what is there be older.
func (b *Bucket) Age(by time.Duration) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for key, one := range b.objects {
		one.at = one.at.Add(-by)
		b.objects[key] = one
	}
}

// signed is whether the request is signed by the key, reckoned from what came
// and from nothing that whoever sent it says of how it was.
func signed(r *http.Request) bool {
	by, is := strings.CutPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 ")
	if !is {
		return false
	}
	parts := map[string]string{}
	for part := range strings.SplitSeq(by, ",") {
		name, value, _ := strings.Cut(strings.TrimSpace(part), "=")
		parts[name] = value
	}
	at := r.Header.Get("X-Amz-Date")
	sent, err := time.Parse("20060102T150405Z", at)
	if err != nil || time.Since(sent).Abs() > 15*time.Minute {
		return false
	}
	scope := at[:8] + "/" + Region + "/s3/aws4_request"
	if parts["Credential"] != KeyID+"/"+scope {
		return false
	}
	names := strings.Split(parts["SignedHeaders"], ";")
	// A header that has a say in what is done is signed, or anybody could add it.
	for name := range r.Header {
		name = strings.ToLower(name)
		if (strings.HasPrefix(name, "x-amz-") || strings.HasPrefix(name, "if-")) && !slices.Contains(names, name) {
			return false
		}
	}
	if !slices.Contains(names, "host") || !slices.IsSorted(names) {
		return false
	}
	var canonical strings.Builder
	fmt.Fprintf(&canonical, "%s\n%s\n", r.Method, r.URL.EscapedPath())
	var query []string
	for name, values := range r.URL.Query() {
		for _, value := range values {
			query = append(query, escaped(name)+"="+escaped(value))
		}
	}
	slices.SortFunc(query, cmp.Compare)
	canonical.WriteString(strings.Join(query, "&") + "\n")
	for _, name := range names {
		value := strings.Join(r.Header.Values(name), ",")
		if name == "host" {
			value = r.Host
		}
		canonical.WriteString(name + ":" + strings.TrimSpace(value) + "\n")
	}
	canonical.WriteString("\n" + parts["SignedHeaders"] + "\n" + r.Header.Get("X-Amz-Content-Sha256"))
	of := sha256.Sum256([]byte(canonical.String()))
	mac := func(key []byte, text string) []byte {
		h := hmac.New(sha256.New, key)
		_, _ = io.WriteString(h, text)
		return h.Sum(nil)
	}
	key := mac(mac(mac(mac([]byte("AWS4"+Secret), at[:8]), Region), "s3"), "aws4_request")
	want := mac(key, "AWS4-HMAC-SHA256\n"+at+"\n"+scope+"\n"+hex.EncodeToString(of[:]))
	return hmac.Equal([]byte(hex.EncodeToString(want)), []byte(parts["Signature"]))
}

// escaped is the text as a signed query spells it.
func escaped(text string) string {
	var out strings.Builder
	for _, b := range []byte(text) {
		if 'a' <= b && b <= 'z' || 'A' <= b && b <= 'Z' || '0' <= b && b <= '9' || strings.IndexByte("-._~", b) >= 0 {
			out.WriteByte(b)
		} else {
			fmt.Fprintf(&out, "%%%02X", b)
		}
	}
	return out.String()
}
