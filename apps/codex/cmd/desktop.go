// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/holder"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/presence"
	"github.com/cyfr/codex/internal/shell"
)

func init() {
	rootCmd.AddCommand(desktopServeCmd)
	desktopServeCmd.Flags().Bool("updated", false, "An update the app started opened it again")
}

// desktopServeCmd is the cyfr the CYFR app's main process starts and
// talks to over its stdin and stdout (internal/desktop): no person runs
// it, and nothing but those messages is written to its stdout. Its setup
// and Ways in act on CYFR's folder (cyfrFolder), as the app's own
// environment names it.
var desktopServeCmd = &cobra.Command{
	Use:    "desktop-serve",
	Short:  "Serve the CYFR app's pages to its main process",
	Hidden: true,
	Args:   cobra.NoArgs,
	RunE: func(cmd *cobra.Command, _ []string) error {
		updated, _ := cmd.Flags().GetBool("updated")
		return runDesktopServe(cmd.Context(), shell.ListenLoopback, os.Stdin, os.Stdout, updated)
	},
}

// runDesktopServe takes the shell's listener through listen, for this
// process alone, its setup and Ways in acting on CYFR's folder
// (cyfrFolder, newDesktopService), whose refusal ends it before anything
// is taken, as does an account service its environment names that is none
// (accountService); reads main's first message, the key the system's key
// store keeps for it; says ready to main, then serves
// until main sends shutdown, its pipe ends, a message to it cannot be
// written, or it sends a line that is not its message.
// Every end locks the device first, saying nothing to main
// (desktop.Service.End): an end signs nobody out. updated is whether an
// update the app started opened it again.
func runDesktopServe(ctx context.Context, listen func() (net.Listener, error), in io.Reader, out io.Writer, updated bool) error {
	folder, err := cyfrFolder()
	if err != nil {
		return err
	}
	directory, err := accountService()
	if err != nil {
		return err
	}
	_ = holder.HardenProcess()
	dir, err := shell.DeviceDir()
	if err != nil {
		return fmt.Errorf("this account's device folder cannot be made (%v)", err)
	}
	accounts, err := shell.AppDir()
	if err != nil {
		return fmt.Errorf("this account's folder for the CYFR app cannot be made (%v)", err)
	}
	ln, err := listen()
	if err != nil {
		return fmt.Errorf("another program holds %s: close the app using port 7340, then open CYFR again (%v)", shell.Listen, err)
	}
	// A write to main that fails ends the service: the app is gone.
	gone := make(chan struct{})
	to := desktop.NewWriter(out, func() { close(gone) })
	svc := newDesktopService(ctx, dir, folder, func(m desktop.Message) { _ = to.Queue(m) })
	svc.Accounts, svc.Directory = desktop.Accounts(accounts), directory
	svc.Passkeys = runtime.GOOS == "darwin" || runtime.GOOS == "windows"
	from := bufio.NewReader(in)
	if svc.Wrap, err = desktop.ReadStore(from); err != nil {
		ln.Close()
		return err
	}
	svc.Prompt = presence.Available()
	svc.Start()
	hs := &http.Server{Handler: svc, ReadHeaderTimeout: 10 * time.Second}
	served := make(chan error, 1)
	go func() { served <- hs.Serve(ln) }()
	defer func() {
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = hs.Shutdown(sctx)
		// Shutdown closes only a listener Serve has begun with: one whose
		// goroutine had not yet run is closed here, by the listener's taker,
		// so nothing is served on the port once this returns.
		_ = ln.Close()
	}()
	if err := to.Queue(svc.Ready()); err != nil {
		return err
	}
	svc.Readied()
	svc.BeginUpdates(updated)
	ran := make(chan error, 1)
	go func() { ran <- svc.Run(from) }()
	select {
	case err := <-ran:
		return err
	case err := <-served:
		svc.End()
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	case <-gone:
		svc.End()
		return errors.New("the CYFR app has gone: a message to it could not be written")
	case <-ctx.Done():
		svc.End()
		return nil
	}
}

// accountService is the account service the app signs in at: cyfr.run, or the
// one its own environment names.
func accountService() (string, error) {
	named := os.Getenv(directoryVar)
	if named == "" {
		return account.DefaultDirectory, nil
	}
	if !account.IsDirectoryURL(named) || !strings.HasPrefix(named, "https://") {
		return "", fmt.Errorf("%s=%s names no account service: give its https address", directoryVar, named)
	}
	return named, nil
}

// newDesktopService is what desktop-serve and a box's screen serve until ctx
// ends, saying to main through tell, which waits on
// nothing; its setup and Ways in act on folder, and its update's record is in
// this user's device folder.
func newDesktopService(ctx context.Context, device, folder string, tell func(desktop.Message)) *desktop.Service {
	host, _ := os.Hostname()
	return &desktop.Service{
		Token:       desktop.NewToken(),
		ReadToken:   desktop.NewToken(),
		Client:      &http.Client{},
		DisplayName: host,
		Tell:        tell,
		Folder:      folder,
		Docker: func(ctx context.Context) desktop.DockerAnswer {
			return dockerCheck(ctx, shell.NewWork(ctx))
		},
		// A setup runs until cyfr ends, whatever the chooser does.
		Setup: func(_ context.Context, folder string, step func(string)) error {
			return setUpHere(ctx, shell.NewWork(ctx), folder, step)
		},
		Ways: func(asking context.Context, folder string, way desktop.WaysAsk) desktop.WaysAnswer {
			return waysOf(asking, shell.NewWork(ctx), folder, way)
		},
		Look:        windowLook,
		LooksItself: os.Getenv("CYFR_NO_UPDATE_CHECK") == "",
		Behind:      windowBehind,
		Offer: func(ctx context.Context, step, target, project string) desktop.UpdatePlan {
			return windowOffer(ctx, step, target, project)
		},
		BeginUpdate:  beginWindowUpdate,
		UpdateRecord: filepath.Join(device, updateRecordName),
		UpdateRuns:   windowUpdateRuns,
		Local: func(project string) (desktop.Local, error) {
			// The reading holds work from here: its caller once it is
			// returned, and this function until then, a panic too.
			work := shell.NewWork(ctx)
			returned := false
			defer func() {
				if !returned {
					work.End()
				}
			}()
			l, err := readLocal(work, project, "the CYFR app")
			if err != nil {
				return desktop.Local{}, engineFailure(err)
			}
			returned = true
			return l, nil
		},
		// A CYFR reached by its link: every connection of its shell and of
		// the engine to its pages goes through the tunnel this opens.
		Tunnel: func(l link.Link, key string) (desktop.Tunnel, error) {
			return link.OpenTunnel(l, key)
		},
	}
}
