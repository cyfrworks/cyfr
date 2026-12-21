// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/shell"
)

// ownListener is what production gives as shell.ListenLoopback, on a port
// of the test's own: its first listener takes a free one and every other
// asks for that same one, which address answers. No test binds shell.Listen.
func ownListener() (listen func() (net.Listener, error), address func() string) {
	var mu sync.Mutex
	taken := "127.0.0.1:0"
	listen = func() (net.Listener, error) {
		mu.Lock()
		defer mu.Unlock()
		ln, err := shell.ListenAt(taken)
		if err == nil {
			taken = ln.Addr().String()
		}
		return ln, err
	}
	address = func() string {
		mu.Lock()
		defer mu.Unlock()
		return taken
	}
	return listen, address
}

// signedInApp signs @ada in to the CYFR app of the account whose own folder
// home is, and answers the first line main then says: the store its key is
// kept under.
func signedInApp(t *testing.T, home string) string {
	t.Helper()
	rec, err := holder.NewWrapped(storeKey)
	if err != nil {
		t.Fatal(err)
	}
	rec.Identifier, rec.Directory, rec.Handle = "per_"+strings.Repeat("a", 64), account.DefaultDirectory, "ada"
	keepsAccount(t, filepath.Join(home, ".cyfr", "app"), rec)
	return fmt.Sprintf(`{"version":%d,"type":"store","key":%q}`+"\n", desktop.Version, account.B64(storeKey))
}

// A message to main that cannot be written ends desktop-serve: with main's
// end of the pipe closed, the write of ready fails, the serve returns,
// saying why, and nothing is served on its port afterwards.
func TestDesktopServeEndsWhenAWriteToMainFails(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	inR, inW := io.Pipe()
	t.Cleanup(func() { inW.Close() })
	outR, outW := io.Pipe()
	outR.Close()
	listen, address := ownListener()
	ended := make(chan error, 1)
	go func() { ended <- runDesktopServe(context.Background(), listen, inR, outW, false) }()
	go func() { _, _ = io.WriteString(inW, `{"version":2,"type":"store"}`+"\n") }()
	select {
	case err := <-ended:
		if err == nil || !strings.Contains(err.Error(), "could not be written") {
			t.Fatalf("desktop-serve ended with %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("desktop-serve went on serving after a write to main failed")
	}
	if c, err := net.DialTimeout("tcp", address(), time.Second); err == nil {
		c.Close()
		t.Fatal("its port is still served")
	}
}

// The app's cyfr binds the shell's listener before it says ready with the
// chooser's address and its run token and, its account signed in under the
// key main's store names, the rail's, holds it alone, and ends when main
// says shutdown, locking and saying no lock of it.
func TestDesktopServeSaysReadyHoldsItsPortAndEndsOnShutdown(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	ended := make(chan error, 1)
	listen, address := ownListener()
	store := signedInApp(t, home)
	go func() { ended <- runDesktopServe(context.Background(), listen, inR, outW, false); outW.Close() }()
	go func() { _, _ = io.WriteString(inW, store) }()
	lines := bufio.NewScanner(outR)
	read := func() map[string]any {
		t.Helper()
		if !lines.Scan() {
			t.Fatalf("cyfr said nothing more (%v)", lines.Err())
		}
		var m map[string]any
		if err := json.Unmarshal(lines.Bytes(), &m); err != nil {
			t.Fatalf("not a message: %q", lines.Text())
		}
		return m
	}
	ready := read()
	url, _ := ready["url"].(string)
	token, ok := strings.CutPrefix(url, "http://127.0.0.1:7340/bootstrap/#token=")
	if ready["type"] != "ready" || ready["version"] != float64(desktop.Version) || !ok || len(token) != 43 {
		t.Fatalf("ready was %v", ready)
	}
	if rail, _ := ready["rail"].(string); !strings.HasPrefix(rail, "http://127.0.0.1:7340/rail/#read=") {
		t.Fatalf("with an account signed in, ready was %v", ready)
	}
	chooser := func() (*http.Response, error) {
		req, err := http.NewRequest(http.MethodGet, "http://"+address()+"/bootstrap/", nil)
		if err != nil {
			return nil, err
		}
		req.Host = shell.Listen
		return http.DefaultClient.Do(req)
	}
	resp, err := chooser()
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("the chooser is not served (%v)", err)
	}
	resp.Body.Close()
	if err := runDesktopServe(context.Background(), listen, strings.NewReader(""), io.Discard, false); err == nil ||
		!strings.Contains(err.Error(), "close the app using port 7340") {
		t.Fatalf("a second cyfr took the port: %v", err)
	}
	for _, name := range []string{"device", "app"} {
		if info, err := os.Stat(filepath.Join(home, ".cyfr", name)); err != nil || !info.IsDir() {
			t.Fatalf("the %s folder is %v (%v)", name, info, err)
		}
	}
	connecting := connectHeld(t, address(), token)
	if _, err := io.WriteString(inW, `{"version":2,"type":"shutdown"}`+"\n"); err != nil {
		t.Fatal(err)
	}
	select {
	case said := <-connecting:
		if !strings.Contains(said, "CYFR locked. Connect again.") {
			t.Fatalf("shutdown did not lock: the Connect under way answered %s", said)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("shutdown left the Connect under way")
	}
	if lines.Scan() {
		t.Fatalf("an end of cyfr said something, which main would take for a lock: %s", lines.Text())
	}
	select {
	case err := <-ended:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("shutdown did not end cyfr")
	}
	if resp, err := chooser(); err == nil {
		resp.Body.Close()
		t.Fatal("the port is still served after shutdown")
	}
}

// The app's cyfr says ready only once main said where its key is kept: a
// first message that is another, or a pipe that ends, ends it with nothing
// said and nothing served.
func TestDesktopServeHearsMainsStoreBeforeItSaysReady(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	for name, first := range map[string]string{"another message": `{"version":2,"type":"lock"}` + "\n", "the pipe's end": ""} {
		t.Run(name, func(t *testing.T) {
			var said bytes.Buffer
			listen, address := ownListener()
			if err := runDesktopServe(t.Context(), listen, strings.NewReader(first), &said, false); !errors.Is(err, desktop.ErrRefused) || said.Len() != 0 {
				t.Fatalf("it ended with %v, having said %q", err, said.String())
			}
			if c, err := net.DialTimeout("tcp", address(), time.Second); err == nil {
				c.Close()
				t.Fatal("its port is still served")
			}
		})
	}
}

// The app signs in at cyfr.run, or at the account service its own environment
// names, by its https address; any other ends it before it takes its port.
func TestDesktopServeTakesItsAccountServiceFromItsEnvironment(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	for set, want := range map[string]string{"": account.DefaultDirectory, "https://accounts.example.com/cyfr": "https://accounts.example.com/cyfr"} {
		t.Setenv(directoryVar, set)
		if got, err := accountService(); err != nil || got != want {
			t.Errorf("with %s=%s the app signs in at %q (%v)", directoryVar, set, got, err)
		}
	}
	for _, set := range []string{"http://accounts.example.com", "accounts.example.com", "https://accounts.example.com/#x"} {
		t.Setenv(directoryVar, set)
		took := false
		listen := func() (net.Listener, error) { took = true; return nil, errors.New("taken") }
		if err := runDesktopServe(t.Context(), listen, strings.NewReader(""), io.Discard, false); err == nil || !strings.Contains(err.Error(), directoryVar+"="+set) || took {
			t.Errorf("with %s=%s desktop-serve answered %v, its port asked for %v", directoryVar, set, err, took)
		}
	}
}

// connectHeld posts the chooser's Connect at listener to a CYFR that takes
// the connection and answers nothing, and returns what it answers, once
// that CYFR was reached.
func connectHeld(t *testing.T, listener, token string) <-chan string {
	t.Helper()
	silent, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	reached, done := make(chan struct{}), make(chan struct{})
	t.Cleanup(func() {
		close(done)
		silent.Close()
	})
	go func() {
		c, err := silent.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		close(reached)
		<-done
	}()
	body, err := json.Marshal(map[string]string{"address": "https://" + silent.Addr().String()})
	if err != nil {
		t.Fatal(err)
	}
	answered := make(chan string, 1)
	go func() {
		req, err := http.NewRequest(http.MethodPost, "http://"+listener+"/bootstrap/connect", bytes.NewReader(body))
		if err != nil {
			answered <- err.Error()
			return
		}
		req.Host = shell.Listen
		req.Header.Set("Origin", shell.Origin)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set(desktop.RunHeader, token)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			answered <- err.Error()
			return
		}
		defer resp.Body.Close()
		raw, _ := io.ReadAll(resp.Body)
		answered <- string(raw)
	}()
	select {
	case <-reached:
	case said := <-answered:
		t.Fatalf("Connect answered before it reached the CYFR: %s", said)
	case <-time.After(10 * time.Second):
		t.Fatal("Connect never reached the CYFR")
	}
	return answered
}

// What the packaged program's help prints says nothing of a sign-in road
// or of a proof, and the command the app starts takes no flag for one, but
// whether an update opened the app again.
func TestDesktopServeHelpShowsNoRoad(t *testing.T) {
	var words bytes.Buffer
	for _, c := range []*cobra.Command{rootCmd, desktopServeCmd} {
		c.SetOut(&words)
		if err := c.Help(); err != nil {
			t.Fatal(err)
		}
		c.SetOut(nil)
	}
	help := strings.ToLower(words.String())
	if !strings.Contains(help, "serve the cyfr app's pages to its main process") {
		t.Fatalf("that is not the command's help:\n%s", help)
	}
	for _, word := range []string{"account-road", "passkey road", "proof"} {
		if strings.Contains(help, word) {
			t.Fatalf("the help prints %q:\n%s", word, help)
		}
	}
	desktopServeCmd.LocalNonPersistentFlags().VisitAll(func(f *pflag.Flag) {
		if f.Name != "help" && f.Name != "updated" {
			t.Errorf("desktop-serve takes --%s", f.Name)
		}
	})
}

// The chooser of the app's cyfr shows CYFR's folder, where its Set up and
// start and Ways in act: the folder CYFR_FOLDER names in the app's
// environment, and with none, cyfr in the account's own folder
// (cyfrFolder). A CYFR_FOLDER that is not a full path is refused before
// anything is served, and desktop-serve takes no folder of its own.
func TestDesktopServeShowsCYFRsFolder(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	named := filepath.Join(t.TempDir(), "setup-here")
	for _, c := range []struct {
		name, set, want string
	}{
		{"CYFR_FOLDER", named, named},
		{"no CYFR_FOLDER", "", filepath.Join(home, "cyfr")},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Setenv(folderVar, c.set)
			if got := shownFolder(t); got != c.want {
				t.Errorf("the chooser shows the folder %q, want %q", got, c.want)
			}
		})
	}
	t.Setenv(folderVar, "setup-here")
	listen, address := ownListener()
	if err := runDesktopServe(t.Context(), listen, strings.NewReader(""), io.Discard, false); err == nil || !strings.HasPrefix(err.Error(), `CYFR_FOLDER is "setup-here", which is not a full path`) {
		t.Errorf("desktop-serve with a relative CYFR_FOLDER answered %v", err)
	}
	if c, err := net.DialTimeout("tcp", address(), time.Second); err == nil {
		c.Close()
		t.Error("desktop-serve served with a relative CYFR_FOLDER")
	}
	if err := desktopServeCmd.Args(desktopServeCmd, []string{named}); err == nil {
		t.Error("desktop-serve takes a folder")
	}
}

// shownFolder is the folder the chooser of a desktop-serve started now
// shows, its state's answer, and ends that serve.
func shownFolder(t *testing.T) string {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	ended := make(chan error, 1)
	listen, address := ownListener()
	store := signedInApp(t, os.Getenv("HOME"))
	go func() { ended <- runDesktopServe(t.Context(), listen, inR, outW, false); outW.Close() }()
	go func() { _, _ = io.WriteString(inW, store) }()
	lines := bufio.NewScanner(outR)
	var ready struct{ URL string }
	if !lines.Scan() || json.Unmarshal(lines.Bytes(), &ready) != nil {
		t.Fatalf("cyfr said no ready (%q, %v)", lines.Text(), lines.Err())
	}
	go func() { _, _ = io.Copy(io.Discard, outR) }()
	token, _ := strings.CutPrefix(ready.URL, "http://127.0.0.1:7340/bootstrap/#token=")
	req, err := http.NewRequest(http.MethodPost, "http://"+address()+"/bootstrap/state", strings.NewReader("{}"))
	if err != nil {
		t.Fatal(err)
	}
	req.Host = shell.Listen
	req.Header.Set("Origin", shell.Origin)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set(desktop.RunHeader, token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var state struct{ Folder string }
	err = json.NewDecoder(resp.Body).Decode(&state)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("the chooser's state answered %d (%v)", resp.StatusCode, err)
	}
	if _, err := io.WriteString(inW, `{"version":2,"type":"shutdown"}`+"\n"); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-ended:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("shutdown did not end cyfr")
	}
	return state.Folder
}
