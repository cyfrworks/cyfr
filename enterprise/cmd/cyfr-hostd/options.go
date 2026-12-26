// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/crypto/acme"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/locus"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
)

// The two modes there are, and where each listens where nobody says.
const (
	behindProxy = "behind-proxy"
	terminate   = "terminate"
)

var usualListen = map[string]string{behindProxy: "127.0.0.1:4001", terminate: ":443"}

type options struct {
	// args are what the rest was read from.
	args   []string
	root   string
	mode   string
	listen string
	// certificate and key are the operator's own, or empty for the CA's at
	// directory, which may write to email.
	certificate, key string
	acme, email      string
	quiet            time.Duration
	open             int
	users            homes.Users
	host             homes.Host
	// locus is what each home has a Locus by, whose image is empty where none
	// has one. profiles is the folder of what its containers are held by.
	locus    locus.Config
	profiles string
	// groups are those that the homes' are in, or were: this node's own, and
	// those of nodes before it that may have left something there.
	groups []string
}

// read is what serve is started with. What is wrong with it is said.
func read(args []string, says io.Writer) (options, error) {
	o := options{args: args, users: homes.DefaultUsers}
	o.host.HomeLimits, o.host.TellerLimits, o.host.DrainWithin = homes.HomeLimits, homes.TellerLimits, homes.DrainWithin
	flags := flag.NewFlagSet("cyfr-hostd serve", flag.ContinueOnError)
	flags.SetOutput(says)
	flags.StringVar(&o.root, "root", operator.DefaultRoot, "the `folder` of hostd.db and of the homes")
	flags.StringVar(&o.mode, "mode", behindProxy, "how requests come: "+behindProxy+", or "+terminate+" to end TLS here")
	flags.StringVar(&o.listen, "listen", "", "the `address` they come to (default "+usualListen[behindProxy]+", or "+usualListen[terminate]+" to end TLS)")
	flags.StringVar(&o.certificate, "tls-certificate", "", "the `file` of a certificate for every home's name (default: one is made for each by ACME, whose terms that agrees to)")
	flags.StringVar(&o.key, "tls-key", "", "the `file` of its key")
	flags.StringVar(&o.acme, "acme-directory", acme.LetsEncryptURL, "the `URL` of the ACME directory of whoever makes certificates")
	flags.StringVar(&o.email, "acme-email", "", "the `address` they may write to")
	flags.StringVar(&o.host.Cyfrd, "cyfrd", "/usr/local/bin/cyfrd", "the `program` that is a home")
	flags.StringVar(&o.host.CyfrTeller, "cyfr-teller", "/usr/local/bin/cyfr-teller", "the `program` that is its teller")
	flags.StringVar(&o.host.Directory, "directory", "", "the account directory's `URL`")
	flags.StringVar(&o.host.Prism, "prism", "", "the `folder` of the built screen")
	flags.StringVar(&o.host.Seed, "seed", "", "the `folder` of the release's seed")
	flags.IntVar(&o.open, "most-open", 100, "how many homes are open at once at the most")
	flags.DurationVar(&o.quiet, "quiet", homes.Quiet, "how long a home rests before it is closed")
	flags.IntVar(&o.users.First, "first-user", o.users.First, "the first `number` of the homes' users")
	flags.IntVar(&o.users.Last, "last-user", o.users.Last, "the last `number` of the homes' users")
	flags.StringVar(&o.locus.Image, "locus", "", "the `image` that each home has a Locus of its own by (default: none has one, and runs nothing)")
	flags.StringVar(&o.profiles, "locus-profiles", "/usr/local/share/cyfr/locus", "the `folder` of guard.json and keeper.json, their seccomp profiles, and of apparmor-profile, the name of the keeper's")
	flags.TextVar(&o.locus.Net, "locus-net", netip.MustParsePrefix("10.212.0.0/16"), "the private `network` that each home's Locus has eight addresses of")
	flags.IntVar(&o.locus.Processors, "locus-processors", 4, "how many processors one home's Locus may keep busy")
	flags.StringVar(&o.locus.Engine.Socket, "engine", "/var/run/docker.sock", "the `socket` of the container engine")
	work := flags.Int64("locus-memory", 4096, "how much memory one home's Locus may have, in `MiB`")
	memory := flags.Int64("home-memory", o.host.HomeLimits.Memory>>20, "how much memory a home's process may have, in `MiB`")
	refuse := func(why string) (options, error) {
		fmt.Fprintln(says, "cyfr-hostd: "+why)
		return o, errors.New(why)
	}
	if err := flags.Parse(args); err != nil {
		return o, err
	}
	usual, isMode := usualListen[o.mode]
	if o.listen == "" {
		o.listen = usual
	}
	at, ofMachine := addressOf(o.listen)
	users := o.users.Check()
	given := map[string]bool{}
	flags.Visit(func(one *flag.Flag) { given[one.Name] = true })
	switch {
	case flags.NArg() > 0:
		return refuse("nothing follows the options")
	case !filepath.IsAbs(o.root) || !filepath.IsAbs(o.host.Cyfrd) || !filepath.IsAbs(o.host.CyfrTeller):
		return refuse("--root, --cyfrd and --cyfr-teller are paths from the root")
	case o.host.Directory == "":
		return refuse("--directory is needed")
	case !isMode:
		return refuse("--mode is " + behindProxy + " or " + terminate)
	case !ofMachine:
		return refuse("--listen is an address and a port, by their numbers")
	// Whoever may connect there is believed about who asks, and what is said
	// there is said in the clear.
	case o.mode == behindProxy && !at.Unmap().IsLoopback():
		return refuse("--listen is an address of this machine alone where a proxy ends TLS")
	case o.mode == behindProxy && (given["tls-certificate"] || given["tls-key"] || given["acme-directory"] || given["acme-email"]):
		return refuse("a certificate is for --mode " + terminate)
	case (o.certificate == "") != (o.key == ""):
		return refuse("--tls-certificate and --tls-key are two halves")
	case o.certificate != "" && (!filepath.IsAbs(o.certificate) || !filepath.IsAbs(o.key)):
		return refuse("--tls-certificate and --tls-key are paths from the root")
	case o.certificate != "" && (given["acme-directory"] || given["acme-email"]):
		return refuse("a certificate is the operator's own or is made by ACME, and not both")
	case o.open < 1 || o.quiet <= 0:
		return refuse("--most-open and --quiet are more than nothing")
	case *memory < 64 || *memory > 1<<30:
		return refuse("--home-memory is 64 MiB at the least")
	case *work < 1024 || *work > 1<<30 || o.locus.Processors < 1:
		return refuse("--locus-memory is 1024 MiB at the least, and --locus-processors one")
	case !filepath.IsAbs(o.profiles) || !filepath.IsAbs(o.locus.Engine.Socket):
		return refuse("--locus-profiles and --engine are paths from the root")
	case users != nil:
		return refuse("--first-user and --last-user: " + users.Error())
	}
	o.root, o.host.HomeLimits.Memory, o.locus.Memory = filepath.Clean(o.root), *memory<<20, *work<<20
	return o, nil
}

// addressOf is the address that is listened at, which is every one there is
// where none is named, and whether it is written as one.
func addressOf(listen string) (netip.Addr, bool) {
	if len(listen) > 0 && listen[0] == ':' {
		listen = "[::]" + listen
	}
	at, err := netip.ParseAddrPort(listen)
	return at.Addr(), err == nil
}

// settings are what a command that no cyfr-hostd is there to do knows the
// homes' programs by: what serve was started with last, and the groups that
// what it left of them may be in. There is no secret among it.
type settings struct {
	Serve  []string `json:"serve"`
	Groups []string `json:"groups"`
}

func settingsOf(root string) string { return filepath.Join(root, "settings.json") }

func (o options) keep() error {
	text, err := json.Marshal(settings{o.args, o.groups})
	if err != nil {
		return err
	}
	path := settingsOf(o.root)
	file, err := os.OpenFile(path+".new", os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	// It is whole on the disk before it is in the place of the last.
	_, err = file.Write(append(text, '\n'))
	if err := errors.Join(err, file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := os.Rename(path+".new", path); err != nil {
		return err
	}
	folder, err := os.Open(o.root)
	if err != nil {
		return err
	}
	return errors.Join(folder.Sync(), folder.Close())
}

// last are the settings at the root, of which there are none before the
// first cyfr-hostd has served homes there.
func last(root string) (had settings, err error) {
	text, err := os.ReadFile(settingsOf(root))
	if errors.Is(err, fs.ErrNotExist) {
		return had, nil
	}
	if err == nil {
		err = json.Unmarshal(text, &had)
	}
	if err != nil {
		return had, fmt.Errorf("%s: %w", settingsOf(root), err)
	}
	return had, nil
}

// kept is what serve was started with last at the root.
func kept(root string) (options, error) {
	had, err := last(root)
	if err != nil {
		return options{}, err
	}
	if had.Serve == nil {
		return options{}, fmt.Errorf("no cyfr-hostd has served homes at %s yet", root)
	}
	o, err := read(had.Serve, io.Discard)
	if err != nil {
		return options{}, fmt.Errorf("%s: %w", settingsOf(root), err)
	}
	// It may have been moved, or be a copy.
	o.root, o.groups = root, had.Groups
	return o, nil
}
