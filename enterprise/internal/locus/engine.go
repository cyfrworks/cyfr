// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locus

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Engine is a container engine at its socket. It speaks Docker's API, of the
// first release that lends a container its own cgroup.
type Engine struct{ Socket string }

const api = "/v1.48"

// refusal is an answer that says the engine did not do it.
type refusal struct {
	status int
	why    string
}

func (r *refusal) Error() string {
	return fmt.Sprintf("the container engine answered %d: %s", r.status, r.why)
}

// isStatus is whether the engine answered so.
func isStatus(err error, status int) bool {
	var is *refusal
	return errors.As(err, &is) && is.status == status
}

const (
	// mostAnswered is how much of an answer is read.
	mostAnswered = 8 << 20
	// answersWithin is how long the engine has to do one thing that takes no
	// time of its own.
	answersWithin = 20 * time.Second
)

// call asks the engine for one thing, and reads what it answers into answer,
// if that is anything.
func (e Engine) call(ctx context.Context, method, path string, query url.Values, body, answer any) error {
	return e.callFor(ctx, answersWithin, method, path, query, body, answer)
}

// callFor is call, of what takes a while.
func (e Engine) callFor(ctx context.Context, within time.Duration, method, path string, query url.Values, body, answer any) error {
	ctx, done := context.WithTimeout(ctx, within)
	defer done()
	var text io.Reader
	if body != nil {
		written, err := json.Marshal(body)
		if err != nil {
			return err
		}
		text = bytes.NewReader(written)
	}
	request, err := http.NewRequestWithContext(ctx, method, "http://engine"+api+path+"?"+query.Encode(), text)
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/json")
	asks := http.Client{Transport: &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, "unix", e.Socket)
		},
	}}
	got, err := asks.Do(request)
	if err != nil {
		return err
	}
	defer got.Body.Close()
	said, err := io.ReadAll(io.LimitReader(got.Body, mostAnswered))
	if err != nil {
		return err
	}
	if got.StatusCode >= 300 && got.StatusCode != http.StatusNotModified {
		var why struct{ Message string }
		_ = json.Unmarshal(said, &why)
		return &refusal{got.StatusCode, strings.TrimSpace(why.Message)}
	}
	if answer == nil {
		return nil
	}
	return json.Unmarshal(said, answer)
}

// gone is whether what was to be taken away is: it is, or it was not there.
func gone(err error) error {
	if isStatus(err, http.StatusNotFound) {
		return nil
	}
	return err
}
