// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/shell"
)

// Two homes have one address on this computer, and are told apart by their
// ids: a folder whose .env names another home than the one opened, whether or
// not anything else of it changed, is sent nothing, and so is a container that
// was started for another home than the one .env names.
func TestAnotherHomeAtTheSameAddressIsNotTheOneOpened(t *testing.T) {
	const other = "anotheranotheran"
	for name, c := range map[string]struct {
		swap  func(s localStack, port int)
		moved bool
		says  string
	}{
		"its settings name another": {func(s localStack, port int) {
			env := strings.Replace(read(s.t, filepath.Join(s.project, ".env")), testHomeLine, "CYFR_INSTANCE_ID="+other+"\n", 1)
			s.edit(".env", env)
			s.runs("c0ffee", s.project, func(c map[string]any) { c["home"] = other }, port)
		}, true, "changed after it was opened here, so nothing was sent to it"},
		"what runs is of another": {func(s localStack, port int) {
			s.runs("dec0de", s.project, func(c map[string]any) { c["home"] = other }, port)
		}, false, "was started for another CYFR than the one .env in"},
		"what runs says of none": {func(s localStack, port int) {
			s.runs("dec0de", s.project, func(c map[string]any) { delete(c, "home") }, port)
		}, false, "was started for another CYFR than the one .env in"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newLocalStack(t)
			cyfr := newListening(t, http.NotFoundHandler())
			s.env(cyfr.port)
			s.runs("c0ffee", s.project, nil, cyfr.port)
			first, err := readFolder(s.project)
			if err != nil {
				t.Fatal(err)
			}
			l, err := readLocal(shell.NewWork(t.Context()), s.project, "screen")
			if err != nil {
				t.Fatal(err)
			}
			if err := l.Answers(t.Context()); err != nil {
				t.Fatalf("the home opened answers %v", err)
			}
			c.swap(s, cyfr.port)
			conns, _ := cyfr.reached()
			err = l.Answers(t.Context())
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Errorf("another home was asked: %v", err)
			}
			if token, _ := l.Shell.SetupToken(t.Context()); token != "" {
				t.Error("another home is offered this one's setup token")
			}
			if now, _ := cyfr.reached(); now != conns {
				t.Errorf("it got %d connections", now-conns)
			}
			next, err := readFolder(s.project)
			if err != nil {
				t.Fatal(err)
			}
			if moved := first.localBound != next.localBound; moved != c.moved || first.Address != next.Address {
				t.Errorf("the folder reads as %+v and then as %+v", first.localBound, next.localBound)
			}
		})
	}
}

// A folder whose .env names no home is none this computer opens.
func TestAFolderThatNamesNoHomeIsNotOpened(t *testing.T) {
	s := newLocalStack(t)
	s.env(4000)
	s.edit(".env", strings.Replace(read(t, ".env"), testHomeLine, "", 1))
	if _, err := readFolder(s.project); err == nil || !strings.Contains(err.Error(), "its .env names no CYFR (CYFR_INSTANCE_ID)") {
		t.Fatalf("the folder reads with %v", err)
	}
}

// The setup token a run here had a home make is offered to that home alone, by
// the one opening of its folder that offered it first, as often as that asks,
// on a connection to the container serving it and to no later one.
func TestTheSetupTokenIsOfferedByOneOpeningToItsOwnHome(t *testing.T) {
	s := newLocalStack(t)
	cyfr := newListening(t, http.NotFoundHandler())
	s.env(cyfr.port)
	open := func() shell.Config {
		t.Helper()
		l, err := readLocal(shell.NewWork(t.Context()), s.project, "screen")
		if err != nil {
			t.Fatal(err)
		}
		return l.Shell
	}
	offers := func(of shell.Config) string {
		token, _ := of.SetupToken(t.Context())
		return token
	}
	first, second := open(), open()
	// Nothing serves the home yet, and an offer that was none binds nobody.
	if got := offers(second); got != "" {
		t.Fatalf("a home that does not run is offered %q", got)
	}
	s.runs("c0ffee", s.project, nil, cyfr.port)
	if one, again := offers(first), offers(first); one != testToken || again != testToken {
		t.Errorf("its first opening offers %q, then %q", one, again)
	}
	if got := offers(second); got != "" {
		t.Errorf("another opening offers %q", got)
	}

	_, through := first.SetupToken(t.Context())
	s.runs("dec0de", s.project, nil, cyfr.port)
	conns, _ := cyfr.reached()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, testPrivateAt+strconv.Itoa(cyfr.port)+"/", nil)
	if err != nil {
		t.Fatal(err)
	}
	if resp, err := through.RoundTrip(req); err == nil {
		resp.Body.Close()
		t.Error("the token's connection was made to another container than the one it was offered to")
	}
	if now, _ := cyfr.reached(); now != conns {
		t.Errorf("it got %d connections", now-conns)
	}
	if env, err := os.ReadFile(".env"); err != nil || strings.Contains(string(env), testToken) {
		t.Errorf(".env holds the token (%v)", err)
	}
}

// CYFR installed again in its folder, at the port it had, is another home at
// the address of the one before: this computer's standing at that one is none
// at it. Its first hello brings the setup token its setup made, and the list
// has it in the other's place from then on.
func TestAHomeSetUpAgainAtTheSamePortIsOfferedItsOwnSetupToken(t *testing.T) {
	const before = "beforebeforebefo"
	s := newLocalStack(t)
	cyfr := newListening(t, http.NotFoundHandler())
	home := testPrivateAt + strconv.Itoa(cyfr.port)
	cyfr.admitting, cyfr.holds = home, s.accounts
	s.env(cyfr.port)
	now := read(t, filepath.Join(s.project, ".env"))
	s.edit(".env", strings.Replace(now, testHomeLine, "CYFR_INSTANCE_ID="+before+"\n", 1))
	a := newLocalApp(t, s.project, s.accounts)
	kept, err := filepath.Glob(filepath.Join(string(a.Accounts), "accounts", "*", "homes.json"))
	if err != nil || len(kept) != 1 {
		t.Fatalf("the app keeps its lists at %v (%v)", kept, err)
	}
	list := shell.Homes(kept[0])
	entry := func() shell.ClientRecord {
		t.Helper()
		l, err := list.Load()
		if err != nil || len(l.Homes) != 1 {
			t.Fatalf("the list holds %+v (%v)", l.Homes, err)
		}
		return l.Homes[home]
	}
	was, err := list.SelectLocal(home, s.project, before, shell.Typed)
	if err == nil {
		err = was.Update(func(c *shell.ClientRecord) bool {
			c.ClientID, c.Certificate = "pcl_before", []byte(`{}`)
			return true
		})
	}
	if had := entry(); err != nil || had.Home != before || had.ClientID != "pcl_before" {
		t.Fatalf("the home before is kept as %+v (%v)", had, err)
	}

	if err := os.WriteFile(filepath.Join(s.project, ".env"), []byte(now), 0o600); err != nil {
		t.Fatal(err)
	}
	s.runs("c0ffee", s.project, nil, cyfr.port)
	a.opens(home, home)
	admission, _ := helloOf(t, cyfr)["admission"].(map[string]any)
	if admission["setup"] != testToken {
		t.Errorf("its first hello brings %v", admission)
	}
	if has := entry(); has.Home != servedHome || has.ClientID != "pcl_1" || has.Project != s.project {
		t.Errorf("it is kept as %+v", has)
	}
}
