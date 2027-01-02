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
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/crypto/acme"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
	"github.com/cyfrworks/cyfr/enterprise/internal/locusdir"
	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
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
	// locus is the host that the node's is at, empty where homes have none, and
	// locusDir the folder in which it and they find each other.
	locus, locusDir string
	// places is whether homes may be placed on other nodes. kvm is the address at which
	// other nodes ask this one to run their homes' virtual machines, empty where it runs
	// none, kvmHost the host at which those homes dial its Locus, kvmMemory how much is
	// for them, and asleep the folder of those that sleep.
	places       bool
	kvm, kvmHost string
	kvmMemory    int64
	asleep       string
	// bucket is the object storage that homes may be kept in, whose name is
	// empty where there is none. prefix is what is the group's of it, and
	// credentials the file of the key to it.
	bucket              replica.S3
	prefix, credentials string
	// groups are those that the homes' are in, or were: this node's own, and
	// those of nodes before it that may have left something there.
	groups []string
}

// asks is every option of serve, in the order they are explained in.
var asks = []string{
	"directory", "root", "mode", "listen", "tls-certificate", "tls-key", "acme-directory", "acme-email",
	"cyfrd", "cyfr-teller", "prism", "seed", "most-open", "quiet", "home-memory", "first-user", "last-user",
	"locus", "locus-dir",
	"place", "kvm-listen", "kvm-host", "kvm-memory", "kvm-asleep",
	"replica-bucket", "replica-region", "replica-credentials", "replica-endpoint", "replica-prefix",
}

// taken is what serve may be started with, and where each of it is read to.
type taken struct {
	*flag.FlagSet
	o      options
	memory *int64
	// directory is the account directory as it was named, each time.
	directory addressed
}

// addressed is the account directory's address as it is named to serve: the
// last time, if it is named more than once, and whether any of them was no
// address of one. What is none is not kept, and is never said again: a
// secret may be in it, whichever comes after it.
type addressed struct {
	last    *string
	refused bool
}

func (a *addressed) String() string { return "" }

func (a *addressed) Set(named string) error {
	if !homes.IsDirectory(named) {
		a.refused = true
		return nil
	}
	*a.last = named
	return nil
}

// takes is every option of serve, with what each is where nobody names it.
func takes(args []string) *taken {
	t := &taken{FlagSet: flag.NewFlagSet("cyfr-hostd serve", flag.ContinueOnError), o: options{args: args, users: homes.DefaultUsers}}
	o, flags := &t.o, t.FlagSet
	o.host.HomeLimits, o.host.TellerLimits, o.host.DrainWithin = homes.HomeLimits, homes.TellerLimits, homes.DrainWithin
	// What is wrong with it is said here, and as it is typed.
	flags.SetOutput(io.Discard)
	flags.Usage = func() {}
	t.directory.last = &o.host.Directory
	flags.Var(&t.directory, "directory", "needed: the `URL` of the account directory, which every home is told and asks who a person is, as https://cyfr.run is. cyfr-hostd asks it too, whether it answers")
	flags.StringVar(&o.root, "root", operator.DefaultRoot, "the `folder` of hostd.db and of every home's folders, which is root's alone")
	flags.StringVar(&o.mode, "mode", behindProxy, "the `mode` requests come by: "+behindProxy+", in the clear from a proxy on this machine that ends TLS, or "+terminate+", to end TLS here")
	flags.StringVar(&o.listen, "listen", "", "the `address` and port requests come to (default "+usualListen[behindProxy]+", or "+usualListen[terminate]+" with --mode "+terminate+")")
	flags.StringVar(&o.certificate, "tls-certificate", "", "with --mode "+terminate+": the `file` of a certificate for every home's name (default: one is made for each home by ACME, whose terms that agrees to)")
	flags.StringVar(&o.key, "tls-key", "", "the `file` of that certificate's key")
	flags.StringVar(&o.acme, "acme-directory", acme.LetsEncryptURL, "the `URL` of the ACME directory of whoever makes the certificates")
	flags.StringVar(&o.email, "acme-email", "", "the `address` they may write to about a certificate")
	flags.StringVar(&o.host.Cyfrd, "cyfrd", "/usr/local/bin/cyfrd", "the `program` that is a home, where the hosting image has it")
	flags.StringVar(&o.host.CyfrTeller, "cyfr-teller", "/usr/local/bin/cyfr-teller", "the `program` that is a home's teller, which keeps its secrets, where the hosting image has it")
	flags.StringVar(&o.host.Prism, "prism", "", "the `folder` of the screen that every home serves to a browser, which the hosting image has at /usr/share/cyfr/prism (default: no home serves one)")
	flags.StringVar(&o.host.Seed, "seed", "", "the `folder` of what a new home begins with, which the hosting image has at /usr/share/cyfr/seed (default: a home begins with nothing)")
	flags.IntVar(&o.open, "most-open", 100, "how `many` homes are open at once at the most: a request for one more is asked to come again")
	flags.DurationVar(&o.quiet, "quiet", homes.Quiet, "how long an open home is idle, with nobody connected and no work of its own, before it is closed; as 10m or 90s")
	t.memory = flags.Int64("home-memory", o.host.HomeLimits.Memory>>20, "how much memory one home's process may have, in `MiB`")
	flags.IntVar(&o.users.First, "first-user", o.users.First, "the first `number` of the users that homes run as, two for each home, which nothing else on the machine runs as")
	flags.IntVar(&o.users.Last, "last-user", o.users.Last, "the last `number` of those users")
	flags.StringVar(&o.locus, "locus", "", "the `host` that this machine's one Locus is at, which every home has its runs, its builds and its programs in, each by a credential of its own (default: homes have none, and run nothing)")
	flags.StringVar(&o.locusDir, "locus-dir", "", "the `folder` in which that Locus and the homes find each other, and in which it has what the homes' programs keep: locus.compose.yml gives the Locus each part of it (default: locus in --root)")
	flags.BoolVar(&o.places, "place", false, "have each home be given a place on whichever node of the group runs virtual machines and has room, of those that this one trusts and was told the address of by 'cyfr-hostd node trust --at' (default: a home has this machine's Locus alone)")
	flags.StringVar(&o.kvm, "kvm-listen", "", "be such a node: the `address` and port at which the nodes that this one trusts ask it, of the group's own network and of no other (default: this machine runs none of another node's)")
	flags.StringVar(&o.kvmHost, "kvm-host", "", "with --kvm-listen: the `host` at which the homes of those nodes reach this machine's Locus, at its three ports")
	flags.Int64Var(&o.kvmMemory, "kvm-memory", 0, "with --kvm-listen: how much memory virtual machines may have in all, in `MiB` (default: all that the machine has free)")
	flags.StringVar(&o.asleep, "kvm-asleep", "", "with --kvm-listen: the `folder` on this machine in which its Locus keeps virtual machines that sleep, so that they are counted (default: none sleep)")
	flags.StringVar(&o.bucket.Bucket, "replica-bucket", "", "the S3 `bucket` that the group's nodes keep homes in, those that `cyfr-hostd home replicate` names (default: none is)")
	flags.StringVar(&o.bucket.Region, "replica-region", "", "the `region` of that bucket")
	flags.StringVar(&o.credentials, "replica-credentials", "", "the `file` of the key to it, which is root's alone: a line AWS_ACCESS_KEY_ID=... and one AWS_SECRET_ACCESS_KEY=... No home is given it")
	flags.StringVar(&o.bucket.Endpoint, "replica-endpoint", "", "the `URL` of an S3 storage that is not AWS's own, with nothing after its port (default: the region's at AWS)")
	flags.StringVar(&o.prefix, "replica-prefix", "", "what every key there `begins` with that is the group's, as homes/eu is (default: nothing)")
	return t
}

// explains is what `cyfr-hostd serve --help` prints: every option, what it
// is for, and what it is where nobody names it.
func explains() string {
	var text strings.Builder
	text.WriteString(`usage: cyfr-hostd serve --directory URL [OPTION ...]

Serves every home under --root, each at its own hostname: a request for one
wakes it, and one that is idle for --quiet is closed. It runs as root, until
it is told to stop by SIGTERM, SIGINT or ` + "`cyfr-hostd node stop`" + `, and closes
every home then. What it is started with is kept at --root, for the commands
that are typed while it does not run.

`)
	flags := takes(nil)
	for _, name := range asks {
		one := flags.Lookup(name)
		value, about := flag.UnquoteUsage(one)
		if is, isFlag := one.Value.(interface{ IsBoolFlag() bool }); isFlag && is.IsBoolFlag() {
			fmt.Fprintf(&text, "  --%s\n        %s\n", name, about)
			continue
		}
		if one.DefValue != "" && !strings.Contains(about, "(default") {
			about += " (default " + one.DefValue + ")"
		}
		fmt.Fprintf(&text, "  --%s %s\n        %s\n", name, strings.ToUpper(value), about)
	}
	return text.String()
}

// read is what serve is started with. What is wrong with it is said, and
// flag.ErrHelp is what it is where help was asked for.
func read(args []string, says io.Writer) (options, error) {
	flags := takes(args)
	o, memory := flags.o, flags.memory
	refuse := func(why string) (options, error) {
		fmt.Fprintln(says, "cyfr-hostd: "+why+"\nusage: cyfr-hostd serve --directory URL [OPTION ...]: `cyfr-hostd serve --help` says what each option is")
		return o, errors.New(why)
	}
	if err := flags.Parse(args); errors.Is(err, flag.ErrHelp) {
		return o, err
	} else if err != nil {
		return refuse(operator.Dashes(err).Error())
	}
	o = flags.o
	usual, isMode := usualListen[o.mode]
	if o.listen == "" {
		o.listen = usual
	}
	at, ofMachine := addressOf(o.listen)
	users := o.users.Check()
	given := map[string]bool{}
	flags.Visit(func(one *flag.Flag) { given[one.Name] = true })
	switch {
	// Each time it is named, and before any of what was typed is kept: what
	// is refused is not said again, since a secret may be in it.
	case flags.directory.refused:
		return refuse("--directory is the account directory's address: http:// or https://, a host name in lower case, its port where that is not the scheme's own, and a path that ends with no slash, with no user, no query and no fragment")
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
	case o.locus != "" && !locusdir.IsHost(o.locus):
		return refuse("--locus is the address or the name that the node's Locus is at, with no port")
	case o.locusDir != "" && !filepath.IsAbs(o.locusDir):
		return refuse("--locus-dir is a path from the root")
	case o.kvm == "" && (given["kvm-host"] || given["kvm-memory"] || given["kvm-asleep"]):
		return refuse("--kvm-listen is needed where anything is said of virtual machines")
	case o.kvm != "" && !isBound(o.kvm):
		return refuse("--kvm-listen is an address and a port, by their numbers")
	case o.kvm != "" && (o.locus == "" || !locusdir.IsHost(o.kvmHost)):
		return refuse("--kvm-listen needs --locus, and --kvm-host: the address or the name at which other machines reach this one's Locus, with no port")
	case o.kvmMemory < 0 || o.kvmMemory > 1<<30:
		return refuse("--kvm-memory is not less than nothing")
	case o.asleep != "" && !filepath.IsAbs(o.asleep):
		return refuse("--kvm-asleep is a path from the root")
	case users != nil:
		return refuse("--first-user and --last-user: " + users.Error())
	case o.bucket.Bucket == "" && (given["replica-region"] || given["replica-credentials"] || given["replica-endpoint"] || given["replica-prefix"]):
		return refuse("--replica-bucket is needed where anything is said of it")
	case o.bucket.Bucket != "" && (!isBucket.MatchString(o.bucket.Bucket) || !isRegion.MatchString(o.bucket.Region)):
		return refuse("--replica-bucket is a bucket's name, with no dot in it, and --replica-region its region, as eu-west-1 is")
	case o.bucket.Bucket != "" && !filepath.IsAbs(o.credentials):
		return refuse("--replica-credentials is the path from the root of the file with the key to --replica-bucket")
	case o.bucket.Endpoint != "" && !isEndpoint(o.bucket.Endpoint):
		return refuse("--replica-endpoint is https:// and a host, and its port where that is not the scheme's own, with nothing after it; it is http:// for this machine alone")
	case o.prefix != "" && !replica.IsKey(o.prefix):
		return refuse("--replica-prefix is names with a slash between them, each of letters, digits, dots, dashes and underscores")
	}
	if o.prefix != "" {
		o.prefix += "/"
	}
	o.root, o.host.HomeLimits.Memory, o.kvmMemory = filepath.Clean(o.root), *memory<<20, o.kvmMemory<<20
	if o.locusDir != "" {
		o.locusDir = filepath.Clean(o.locusDir)
	}
	return o, nil
}

var (
	isBucket = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$`)
	isRegion = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)
)

// isEndpoint is whether the text is where an S3 storage may be. What is sent
// there in the clear is every home of the group, so it is this machine then.
func isEndpoint(text string) bool {
	at, err := url.Parse(text)
	if err != nil || at.Host == "" || text != at.Scheme+"://"+at.Host || at.User != nil {
		return false
	}
	host, err := netip.ParseAddr(at.Hostname())
	return at.Scheme == "https" || at.Scheme == "http" && (at.Hostname() == "localhost" || err == nil && host.IsLoopback())
}

// isBound is whether the text is an address of a machine and a port of it.
func isBound(text string) bool {
	_, is := addressOf(text)
	return is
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

// nobodyServed is why nothing is to be done at the root: whoever has a hosting elsewhere names
// it with each command.
func nobodyServed(root string) error {
	return fmt.Errorf("no cyfr-hostd has served homes at %s yet: --root says where yours are", root)
}

// kept is what serve was started with last at the root.
func kept(root string) (options, error) {
	had, err := last(root)
	if err != nil {
		return options{}, err
	}
	if had.Serve == nil {
		return options{}, nobodyServed(root)
	}
	o, err := read(had.Serve, io.Discard)
	if err != nil {
		return options{}, fmt.Errorf("%s: %w", settingsOf(root), err)
	}
	// It may have been moved, or be a copy.
	o.root, o.groups = root, had.Groups
	return o, nil
}
