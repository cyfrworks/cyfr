// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package loginpage tells a CYFR by its sign-in page: the one page of any
// CYFR that names the directory its accounts live at.
package loginpage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/net/html"
)

// Why a sign-in page names no directory of accounts
// (contracts/vectors/login_directory.json, pages[].refused).
var (
	errDirectoryMissing   = errors.New("missing")
	errDirectoryDuplicate = errors.New("duplicate")
	errDirectoryInvalid   = errors.New("invalid")
)

const directoryAttribute = "data-account-directory"

// What a CYFR answers whoever comes through a proxy that leaves out by which
// scheme they came, or for which host (contracts/vectors/login_directory.json,
// unsaid).
var (
	ErrSchemeUnsaid = errors.New("its proxy does not pass X-Forwarded-Proto")
	ErrHostUnsaid   = errors.New("its proxy does not pass the Host")
)

// unsaid is which of them answer, a CYFR's refusal, is, or nil.
func unsaid(answer *http.Response) error {
	var refusal struct {
		Reason string `json:"reason"`
	}
	body, err := io.ReadAll(io.LimitReader(answer.Body, maxLoginPage))
	if err != nil || answer.StatusCode != http.StatusServiceUnavailable || json.Unmarshal(body, &refusal) != nil {
		return nil
	}
	switch refusal.Reason {
	case "scheme_unsaid":
		return ErrSchemeUnsaid
	case "host_unsaid":
		return ErrHostUnsaid
	}
	return nil
}

// maxLoginPage bounds the sign-in page read: it is one server-rendered
// page.
const maxLoginPage = 1 << 20

// readDirectory reads the directory from a sign-in page's HTML: the one
// data-account-directory attribute of any element, read as HTML reads
// attributes, so the name in text or inside another attribute's value is
// no attribute. Its value is an https directory URL. No such attribute,
// more than one, or one naming anything else is refused.
func readDirectory(page []byte) (string, error) {
	var values []string
	z := html.NewTokenizer(bytes.NewReader(page))
	for {
		switch z.Next() {
		case html.ErrorToken:
			return directoryOf(values)
		case html.StartTagToken, html.SelfClosingTagToken:
			for _, a := range z.Token().Attr {
				if a.Namespace == "" && a.Key == directoryAttribute {
					values = append(values, a.Val)
				}
			}
		}
	}
}

func directoryOf(values []string) (string, error) {
	switch len(values) {
	case 0:
		return "", errDirectoryMissing
	case 1:
	default:
		return "", errDirectoryDuplicate
	}
	if !isDirectory(values[0]) || !strings.HasPrefix(values[0], "https://") {
		return "", errDirectoryInvalid
	}
	return values[0], nil
}

// busy is said of a CYFR that answers no more connections for a moment, which
// is a CYFR and no wrong address.
const busy = "This CYFR takes no more connections from this computer for a moment. Try again in a minute."

// Read reads the directory home names on its sign-in page (/login)
// with one GET that carries no credential and follows no redirect,
// bounded in time and size. Anything but a 200 page naming one valid
// directory is refused; a request that got no answer is its transport's
// error, in the chain.
func Read(ctx context.Context, client *http.Client, home string) (string, error) {
	if !isHome(home) {
		return "", fmt.Errorf("%q is not a CYFR's address", home)
	}
	c := http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Timeout:       10 * time.Second,
	}
	if client != nil {
		c.Transport = client.Transport
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, home+"/login", nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Accept", "text/html")
	resp, err := c.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK:
	case http.StatusTooManyRequests:
		return "", errors.New(busy)
	default:
		if err := unsaid(resp); err != nil {
			return "", err
		}
		return "", fmt.Errorf("the sign-in page at %s answered HTTP %d", home, resp.StatusCode)
	}
	page, err := io.ReadAll(io.LimitReader(resp.Body, maxLoginPage+1))
	if err != nil {
		return "", fmt.Errorf("the sign-in page at %s did not come whole (%w)", home, err)
	}
	if len(page) > maxLoginPage {
		return "", fmt.Errorf("the sign-in page at %s is larger than a sign-in page", home)
	}
	directory, err := readDirectory(page)
	if err != nil {
		return "", fmt.Errorf("the sign-in page at %s names no directory of accounts (%w)", home, err)
	}
	return directory, nil
}

const maxPort = 65535

var (
	hostShape = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$`)
	portShape = regexp.MustCompile(`^(0|[1-9][0-9]{0,4})$`)
	pathShape = regexp.MustCompile(`^(/[A-Za-z0-9._~!$&'()*+,;=:@%-]+)*$`)
)

func isHost(s string) bool { return len(s) <= 253 && hostShape.MatchString(s) }

// origin is a home's one spelling: http or https, the lowercase host and
// a port only when it is not the scheme's default.
func origin(u *url.URL) (string, bool) {
	if (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || u.RawQuery != "" || u.ForceQuery ||
		u.Fragment != "" || u.Opaque != "" || !isHost(u.Hostname()) {
		return "", false
	}
	o := u.Scheme + "://" + u.Hostname()
	if p := u.Port(); p != "" {
		// A port has one spelling too.
		if n, err := strconv.Atoi(p); err != nil || !portShape.MatchString(p) || n > maxPort {
			return "", false
		}
		if !(u.Scheme == "http" && p == "80") && !(u.Scheme == "https" && p == "443") {
			o += ":" + p
		}
	}
	return o, true
}

// isHome is whether s names a home (a CYFR's origin) in its one spelling.
func isHome(s string) bool {
	if len(s) > 300 || strings.Contains(s, "#") {
		return false
	}
	u, err := url.Parse(s)
	if err != nil {
		return false
	}
	o, ok := origin(u)
	return ok && s == o
}

// isDirectory is whether s is a directory URL: a home's origin and an
// optional path of segments with no trailing slash, at most 2048 bytes.
func isDirectory(s string) bool {
	if len(s) > 2048 || strings.ContainsAny(s, "#?") {
		return false
	}
	u, err := url.Parse(s)
	if err != nil {
		return false
	}
	o, ok := origin(u)
	return ok && strings.HasPrefix(s, o) && pathShape.MatchString(s[len(o):])
}
