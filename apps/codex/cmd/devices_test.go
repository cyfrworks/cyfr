// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

const (
	kvmEnv = access.KVMSetting
	tunEnv = access.TunSetting
)

// devicesHere stands in for a machine that has both devices a person's
// computer of their own needs, or lacks them.
func devicesHere(t *testing.T, has bool) {
	t.Helper()
	saved := machine.devices
	t.Cleanup(func() { machine.devices = saved })
	machine.devices = func() bool { return has }
}

// deviceLines is .env's device settings as values give them: kvm, then
// tun.
func deviceLines(kvm, tun string) string {
	return kvmEnv + "=" + kvm + "\n" + tunEnv + "=" + tun + "\n"
}

// devicesAre fails unless .env holds kvm and tun as its device settings,
// "<unset>" for a setting it does not assign.
func devicesAre(t *testing.T, kvm, tun string) {
	t.Helper()
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		t.Fatal(err)
	}
	got := func(name string) string {
		if v, ok := values[name]; ok {
			return v
		}
		return "<unset>"
	}
	if got(kvmEnv) != kvm || got(tunEnv) != tun {
		t.Errorf(".env's devices are %s=%q and %s=%q, want %q and %q", kvmEnv, got(kvmEnv), tunEnv, got(tunEnv), kvm, tun)
	}
}

// runInitHere runs the first run in the working directory and answers its
// output.
func runInitHere(t *testing.T) string {
	t.Helper()
	var out bytes.Buffer
	if err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out); err != nil {
		t.Fatalf("the first run: %v\n%s", err, out.String())
	}
	return out.String()
}

// The first run gives the devices only to a project it makes: there each is the
// machine's, both or neither. In a project that exists it writes no device
// line, whatever the machine has, and leaves the lines it finds as they
// are: where the machine could run each person's programs in a computer of
// their own and .env does not give the devices, it says that cyfr update
// turns that on.
func TestInitGivesTheDevicesOnlyToAProjectItMakes(t *testing.T) {
	for name, m := range map[string]struct {
		has      bool
		kvm, tun string
	}{
		"both here": {true, "/dev/kvm", "/dev/net/tun"},
		"none here": {false, "", ""},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, m.has)
			newInitProject(t)
			forgetSetup(t)
			docker := &markedDocker{marks: map[string]string{}}
			useRealEngine(t, docker)
			out := runInitHere(t)
			devicesAre(t, m.kvm, m.tun)
			if strings.Contains(out, devicesUpdateGives) {
				t.Errorf("init of a new project says cyfr update gives the devices:\n%s", out)
			}
			// What it asks is whether a join was left, as every command that comes
			// into the folder does.
			for _, call := range docker.calls {
				if !strings.HasPrefix(call, "ps -a ") {
					t.Errorf("init of a project it makes asked Docker for what it holds: %q", call)
				}
			}

			for env, says := range map[string]bool{
				"CYFR_BROWSER=none\nCYFR_PORT=4000\n":                                           m.has,
				"CYFR_BROWSER=none\nCYFR_PORT=4000\n" + deviceLines("", ""):                     m.has,
				"CYFR_BROWSER=none\nCYFR_PORT=4000\n" + deviceLines("/dev/sda", ""):             m.has,
				"CYFR_BROWSER=none\nCYFR_PORT=4000\n" + deviceLines("/dev/kvm", "/dev/net/tun"): false,
			} {
				if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
					t.Fatal(err)
				}
				before, _ := access.EnvValues([]byte(env))
				out := runInitHere(t)
				after, err := access.ReadEnvValues(".env")
				if err != nil {
					t.Fatal(err)
				}
				for _, d := range vmDevices {
					v, assigned := after[d.env]
					w, was := before[d.env]
					if v != w || assigned != was {
						t.Errorf("init in a project whose .env is %q left %s as %q (assigned %t)", env, d.env, v, assigned)
					}
				}
				if strings.Contains(out, kvmEnv) || strings.Contains(out, tunEnv) {
					t.Errorf("init in a project whose .env is %q names a device setting:\n%s", env, out)
				}
				if got := strings.Contains(out, devicesUpdateGives+"\n"); got != says {
					t.Errorf("init in a project whose .env is %q says cyfr update gives the devices: %t, want %t:\n%s", env, got, says, out)
				}
			}
		})
	}
}

// A project whose folder holds no .env but whose volumes Docker still
// holds, which a person's data outlives the folder's files in (cyfr
// uninstall keeps them), is no new project: the first run gives it its name
// again and no device, so no start removes their kept folders unasked, and says
// cyfr update turns them on.
func TestInitGivesNoDeviceToAProjectDockerHoldsVolumesOf(t *testing.T) {
	for name, c := range map[string]struct {
		marked, volumes string
		given           bool
	}{
		"volumes of its name": {marked: "cyfr-old", volumes: "cyfr-old_homes\ncyfr-old_data\n"},
		"none":                {given: true},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, true)
			dir := newInitProject(t)
			forgetSetup(t)
			docker := &markedDocker{marks: map[string]string{}, under: observedDocker(func(_ context.Context, call access.Call) (access.Result, error) {
				if call.Args[0] != "volume" {
					return access.Result{}, nil
				}
				return access.Result{Stdout: []byte(c.volumes)}, nil
			})}
			if c.marked != "" {
				docker.marks[c.marked] = dir
				recorded(t, dir, c.marked)
			}
			useRealEngine(t, docker)
			out := runInitHere(t)
			if c.given {
				devicesAre(t, "/dev/kvm", "/dev/net/tun")
			} else {
				devicesAre(t, "", "")
			}
			if got := strings.Contains(out, devicesUpdateGives+"\n"); got == c.given {
				t.Errorf("init says cyfr update gives the devices: %t, want %t:\n%s", got, !c.given, out)
			}
			if got := projectName(dir); c.marked != "" && got != c.marked {
				t.Errorf("init named the project %s, want the one Docker holds of this folder, %s", got, c.marked)
			}
			if want := "volume ls -q --filter label=" + projectLabel + "=" + c.marked; c.marked != "" && !slices.Contains(docker.calls, want) {
				t.Errorf("init asked docker %q, want %q among it", docker.calls, want)
			}
		})
	}
}

// A Docker that does not say whether it holds the folder's project stops the
// first run, which would else name a second one beside it.
func TestInitStopsWhereDockerDoesNotSayWhoseTheStackIs(t *testing.T) {
	newInitProject(t)
	forgetSetup(t)
	useRealEngine(t, nil)
	openEngine = func(dir string) (stackEngine, error) {
		return access.Open(dir, observedDocker(func(_ context.Context, call access.Call) (access.Result, error) {
			if call.Args[0] == "ps" {
				return access.Result{}, nil
			}
			return access.Result{ExitCode: 1, Stderr: []byte("permission denied")}, errors.New("docker exited with status 1")
		}))
	}
	var out bytes.Buffer
	err := firstRunHere(context.Background(), initOptions{noPull: true}, &out, &out)
	if err == nil || !strings.Contains(err.Error(), "Docker could not say whose the stack is (permission denied)") {
		t.Errorf("the first run answered %v\n%s", err, out.String())
	}
	if exists(".env") {
		t.Error("the first run wrote .env")
	}
}

// The commands that start the stack as .env stands refuse a device .env
// names that this machine does not have, by the sentence that says what
// mends it, never naming the value.
func TestADeviceThisMachineLacksIsNotPassedToDocker(t *testing.T) {
	devicesHere(t, false)
	t.Chdir(t.TempDir())
	if err := os.WriteFile(".env", []byte("CYFR_BROWSER=none\n"+deviceLines("/dev/kvm", "/dev/net/tun")), 0o600); err != nil {
		t.Fatal(err)
	}
	want := kvmEnv + " in .env is not a device this machine has for CYFR, so nothing was started. Run `cyfr update`, which writes what this machine has, then run `cyfr up` again"
	if err := refuseDevices("cyfr up"); err == nil || err.Error() != want {
		t.Fatalf("a .env naming devices this machine lacks answered %v, want %q", err, want)
	}
}

// The first run over a .env that exists (a run stopped before its compose
// file was laid down) writes no device: the update that first gives them
// says what that removes, and the run says it is cyfr update that does.
func TestTheFirstRunOverAnEnvThatExistsLeavesTheDevicesToTheUpdate(t *testing.T) {
	devicesHere(t, true)
	newInitProject(t)
	useFakeEngine(t)
	if err := os.WriteFile(".env", []byte("CYFR_BROWSER=none\nCYFR_PORT=4000\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	out := runInitHere(t)
	devicesAre(t, "<unset>", "<unset>")
	if !strings.Contains(out, devicesUpdateGives+"\n") || strings.Contains(out, devicesSignInAgain) {
		t.Fatalf("the first run over a .env that exists does not say cyfr update gives the devices, or says what the update says:\n%s", out)
	}
}

// cyfr up adding the keys .env lacks before the update that first gives the
// devices leaves that update its sentence.
func TestUpBeforeTheUpdateLeavesTheSentenceToIt(t *testing.T) {
	devicesHere(t, true)
	newUpdateScenario(t, shippedCompose(t), nil)
	said := func() bool {
		askWith(t, true, strings.NewReader("no\n"))
		var out bytes.Buffer
		if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil {
			t.Fatalf("a declined update answered %v:\n%s", err, out.String())
		}
		return strings.Contains(out.String(), devicesSignInAgain+"\n")
	}
	if !said() {
		t.Fatal("before cyfr up, the offer does not say programs sign in again")
	}
	if _, err := ensureEnvKeys(); err != nil {
		t.Fatal(err)
	}
	devicesAre(t, "<unset>", "<unset>")
	if !said() {
		t.Error("after cyfr up, the update that first gives the devices says nothing of signing in again")
	}
}

// cyfr update writes the devices as this machine has them over whatever
// .env held, at the switch and on a home on its release already.
func TestUpdateWritesTheDevicesThisMachineHas(t *testing.T) {
	for name, m := range map[string]struct {
		has      bool
		kvm, tun string
		others   []string
	}{
		"both here": {true, "/dev/kvm", "/dev/net/tun", []string{"", deviceLines("", ""), deviceLines("", "/dev/net/tun"), deviceLines("/dev/sda", "/dev/net/tun")}},
		"none here": {false, "", "", []string{deviceLines("/dev/kvm", "/dev/net/tun"), deviceLines("/dev/kvm", ""), deviceLines("/dev/sda", "")}},
	} {
		for release, compose := range map[string]func(*testing.T) []byte{
			"switch":         shippedCompose,
			"on its release": func(t *testing.T) []byte { return switched(shippedCompose(t)) },
		} {
			for _, other := range m.others {
				t.Run(name+", "+release+", "+strings.ReplaceAll(other, "\n", " "), func(t *testing.T) {
					devicesHere(t, m.has)
					s := newUpdateScenario(t, compose(t), nil)
					s.edit(".env", scenarioEnv+other)
					if out, err := s.run(context.Background()); err != nil {
						t.Fatalf("update: %v\n%s", err, out)
					}
					devicesAre(t, m.kvm, m.tun)
				})
			}
		}
	}
}

// What an update says of the devices, before it changes anything: the
// update that first gives the Locus services both devices, which only an
// update does, that each person signs their programs in again, in the
// change it shows before its question, a home on its release's too; the update
// that takes them away, since the machine no longer has them, that a
// program kept in a person's own computer does not start, said and not
// asked. No other update says either. At a terminal or with --yes, a
// device setting this machine does not have is emptied first, both
// together, and said at once, whatever the update is then answered.
func TestUpdateSaysWhatItDoesToTheDevices(t *testing.T) {
	const on, off, neither = "on", "off", ""
	strayKVM := kvmEnv + " in .env was not a device this machine has for CYFR, so cyfr emptied it.\n"
	strayTun := tunEnv + " in .env was not a device this machine has for CYFR, so cyfr emptied it.\n"
	for name, c := range map[string]struct {
		has  bool
		env  string
		says string
		// emptied is what the update says at once as it empties the
		// device settings, before anything else.
		emptied string
	}{
		"none named, both here":         {true, "", on, ""},
		"tun named, both here":          {true, deviceLines("", "/dev/net/tun"), on, ""},
		"another path named, both here": {true, deviceLines("/dev/sda", "/dev/net/tun"), on, strayKVM},
		"both named, both here":         {true, deviceLines("/dev/kvm", "/dev/net/tun"), neither, ""},
		"none named, none here":         {false, "", neither, ""},
		"tun named, none here":          {false, deviceLines("", "/dev/net/tun"), neither, strayTun},
		"both named, none here":         {false, deviceLines("/dev/kvm", "/dev/net/tun"), off, devicesGone("update") + "\n"},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, c.has)
			said := func(out string) string {
				switch {
				case strings.Contains(out, devicesSignInAgain+"\n") && !strings.Contains(out, devicesGone("update")):
					return on
				case strings.Contains(out, devicesGone("update")+"\n") && !strings.Contains(out, devicesSignInAgain):
					return off
				case !strings.Contains(out, devicesGone("update")) && !strings.Contains(out, devicesSignInAgain):
					return neither
				}
				return "both"
			}

			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", scenarioEnv+c.env)
			askWith(t, true, strings.NewReader("no\n"))
			var out bytes.Buffer
			closing, left := "Nothing changed", scenarioEnv+c.env
			if c.emptied != "" {
				closing, left = "Nothing else changed", scenarioEnv+deviceLines("", "")
			}
			if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil || !strings.HasPrefix(out.String(), c.emptied) ||
				!strings.HasSuffix(out.String(), "Update your CYFR? (yes/no) [no]: "+closing+". Run cyfr update again when you want this release.\n") {
				t.Fatalf("a declined update answered %v:\n%s", err, out.String())
			}
			if got := said(out.String()); got != c.says {
				t.Errorf("the offer says %q of the devices, want %q:\n%s", got, c.says, out.String())
			}
			if c.emptied == "" {
				s.onlyReadTheSchema()
			} else {
				// The emptying came into the folder by the one way, and nothing else
				// ran but the offer's reads.
				if log := s.log(); !slices.Equal(log, append([]string{"ENGINE lock update", "ENGINE resume"}, s.offerReads()...)) {
					t.Errorf("the update ran:\n%s", strings.Join(log, "\n"))
				}
				s.composeUnchanged()
				s.noBackups()
			}
			if got := read(t, filepath.Join(s.project, ".env")); got != left {
				t.Errorf("a declined update left .env as %q, want %q", got, left)
			}

			s = newUpdateScenario(t, switched(shippedCompose(t)), nil)
			s.edit(".env", scenarioEnv+c.env)
			got, err := s.run(context.Background())
			if err != nil {
				t.Fatalf("an update on its release answered %v:\n%s", err, got)
			}
			first := "This CYFR is on release 0.9.0 already, so there is nothing to switch; cyfr update starts it and waits for every service of its stack.\n"
			want := c.emptied + "Verifying the manifest of release 0.9.0...\n" + map[string]string{
				on:      "This CYFR is on release 0.9.0 already, so there is nothing to switch; cyfr update writes this machine's devices to .env, starts it and waits for every service of its stack.\n" + devicesSignInAgain + "\n",
				off:     first,
				neither: first,
			}[c.says] + "Starting release 0.9.0...\n"
			if !strings.HasPrefix(got, want) {
				t.Errorf("an update on its release does not begin %q:\n%s", want, got)
			}
		})
	}
}

// cyfr update makes the device settings true whatever it is then asked or
// refused: at a terminal or with --yes it empties a device setting this
// machine does not have, both together, and says so at once, before the
// change and its question. On a machine that lost the devices .env passes,
// it says that from this update on programs run in spaces; for a value cyfr
// never writes, on a machine that has both, that it emptied it, and then
// asks to give them as any update does. Declined, it changed that and
// nothing else, and cyfr up starts. With no terminal and no --yes it changes
// nothing.
func TestADeclinedUpdateStillEmptiesADeviceThisMachineDoesNotHave(t *testing.T) {
	for name, c := range map[string]struct {
		has          bool
		compose      func(*testing.T) []byte
		env, said    string
		asks, closes string
	}{
		"a machine that lost the devices, at the switch": {false, shippedCompose, deviceLines("/dev/kvm", "/dev/net/tun"),
			devicesGone("update") + "\n", "Update your CYFR? (yes/no) [no]: ",
			"Nothing else changed. Run cyfr update again when you want this release.\n"},
		"a value cyfr does not write, on its release": {true, func(t *testing.T) []byte { return switched(shippedCompose(t)) }, deviceLines("/dev/null", ""),
			kvmEnv + " in .env was not a device this machine has for CYFR, so cyfr emptied it.\n", devicesSignInAgain + "\nUpdate your CYFR? (yes/no) [no]: ",
			"Nothing else changed. Run cyfr update again when you want each person's programs in a computer of their own.\n"},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, c.has)
			s := newUpdateScenario(t, c.compose(t), nil)
			s.edit(".env", scenarioEnv+c.env)
			if err := refuseDevices("cyfr up"); err == nil {
				t.Fatal("the test's premise: cyfr up is refused for .env's devices")
			}

			var out bytes.Buffer
			askWith(t, false, strings.NewReader(""))
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{})
			if got := read(t, filepath.Join(s.project, ".env")); got != scenarioEnv+c.env || strings.Contains(out.String(), "emptied") {
				t.Fatalf("an update with no terminal and no --yes (%v), changed .env to %q:\n%s", err, got, out.String())
			}

			askWith(t, true, strings.NewReader("no\n"))
			out.Reset()
			if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil {
				t.Fatalf("a declined update answered %v:\n%s", err, out.String())
			}
			said := out.String()
			if !strings.HasPrefix(said, c.said) || strings.Count(said, c.said) != 1 || !strings.HasSuffix(said, c.asks+c.closes) {
				t.Errorf("a declined update said:\n%s\nwant it to begin %q, once, and end %q", said, c.said, c.asks+c.closes)
			}
			devicesAre(t, "", "")
			if err := refuseDevices("cyfr up"); err != nil {
				t.Errorf("after the declined update cyfr up is refused: %v", err)
			}
		})
	}
}

// The emptying is a change to the stack, made under its lock: while another
// cyfr command holds it the update is refused with the lock's sentence,
// says nothing of the devices and leaves .env as it was.
func TestAnUpdateEmptiesNoDeviceWhileAnotherCommandHoldsTheLock(t *testing.T) {
	devicesHere(t, false)
	s := newUpdateScenario(t, shippedCompose(t), nil)
	env := scenarioEnv + deviceLines("/dev/kvm", "/dev/net/tun")
	s.edit(".env", env)
	s.engine.mu.Lock()
	s.engine.holder = "up"
	s.engine.mu.Unlock()
	var out bytes.Buffer
	err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: true})
	if err == nil || !strings.Contains(err.Error(), "Another cyfr command holds CYFR's lock (`up`)") || !strings.Contains(err.Error(), "Nothing was changed") {
		t.Errorf("the update answered %v", err)
	}
	if got := read(t, filepath.Join(s.project, ".env")); got != env || out.Len() != 0 {
		t.Errorf("the update changed .env to %q and said:\n%s", got, out.String())
	}
}

// An update refused before its question empties them too, said first: by
// the home step's own refusal, here its release's manifest, and by the
// program step's, here the newest release unread, and one this CYFR cannot go
// on to, which says that it changed nothing else.
func TestAnUpdateRefusedBeforeItsQuestionStillEmptiesADeviceThisMachineDoesNotHave(t *testing.T) {
	for name, refuse := range map[string]func(t *testing.T) error{
		"the manifest": func(t *testing.T) error {
			fetchManifest = func(context.Context, string) (*release.Manifest, error) {
				return nil, errors.New("dial tcp: lookup github.com: no such host")
			}
			var out bytes.Buffer
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: true})
			if !strings.HasPrefix(out.String(), devicesGone("update")+"\n") {
				t.Errorf("the update said:\n%s\nwant it to begin %q", out.String(), devicesGone("update"))
			}
			return err
		},
		"the program step": func(t *testing.T) error {
			saved := latestRelease
			t.Cleanup(func() { latestRelease = saved })
			latestRelease = func(context.Context) (string, error) {
				return "", errors.New("dial tcp: lookup api.github.com: no such host")
			}
			var out bytes.Buffer
			err := runUpdate(context.Background(), &out, &out, updateOptions{yes: true})
			if !strings.Contains(out.String(), devicesGone("update")+"\n") {
				t.Errorf("the update said:\n%s\nwant it to say %q", out.String(), devicesGone("update"))
			}
			return err
		},
		"the schema": func(t *testing.T) error {
			saved := latestRelease
			t.Cleanup(func() { latestRelease = saved })
			latestRelease = func(context.Context) (string, error) { return "0.10.0", nil }
			fetchManifest = func(_ context.Context, v string) (*release.Manifest, error) {
				return &release.Manifest{Version: v, Images: testImages, SchemaFingerprint: schemaOther}, nil
			}
			var out bytes.Buffer
			err := runUpdate(context.Background(), &out, &out, updateOptions{yes: true})
			if err == nil || !strings.Contains(err.Error(), "there is no upgrade path between them, so nothing was stopped, and nothing else was changed.\n") {
				t.Errorf("the update answered %v, having said:\n%s", err, out.String())
			}
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, false)
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
			if err := refuse(t); err == nil {
				t.Fatal("the test's premise: the update is refused")
			}
			devicesAre(t, "", "")
			if err := refuseDevices("cyfr up"); err != nil {
				t.Errorf("after the refused update cyfr up is refused: %v", err)
			}
		})
	}
}

// An update on its release that would first give the devices asks before
// it changes anything, as an offered update does: declined, or with no
// terminal and no --yes, nothing changes and nothing starts; answered yes,
// it writes them and starts. One on its release with nothing to give asks
// nothing.
func TestAnUpdateOnItsReleaseAsksBeforeItFirstGivesTheDevices(t *testing.T) {
	text := "Verifying the manifest of release 0.9.0...\nThis CYFR is on release 0.9.0 already, so there is nothing to switch; cyfr update writes this machine's devices to .env, starts it and waits for every service of its stack.\n" + devicesSignInAgain + "\n"
	for name, c := range map[string]struct {
		terminal bool
		answer   string
		yes      bool
		err      string
		out      string
		given    bool
	}{
		"declined":     {true, "no\n", false, "", text + "Update your CYFR? (yes/no) [no]: Nothing changed. Run cyfr update again when you want each person's programs in a computer of their own.\n", false},
		"no terminal":  {false, "", false, "Nothing changed: there is no terminal to confirm the update on. Run it again with --yes to make it, or at a terminal", text, false},
		"answered yes": {true, "yes\n", false, "", text + "Update your CYFR? (yes/no) [no]: Starting release 0.9.0...\n", true},
		"--yes":        {false, "", true, "", text + "Starting release 0.9.0...\n", true},
	} {
		t.Run(name, func(t *testing.T) {
			devicesHere(t, true)
			s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
			askWith(t, c.terminal, strings.NewReader(c.answer))
			var out bytes.Buffer
			err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: c.yes})
			if (err == nil) != (c.err == "") || (err != nil && err.Error() != c.err) {
				t.Fatalf("the update answered %v, want %q:\n%s", err, c.err, out.String())
			}
			if !strings.HasPrefix(out.String(), c.out) {
				t.Errorf("the update said %q, want it to begin %q", out.String(), c.out)
			}
			if c.given {
				devicesAre(t, "/dev/kvm", "/dev/net/tun")
				return
			}
			if got := read(t, filepath.Join(s.project, ".env")); got != scenarioEnv {
				t.Errorf("the update left .env as %q", got)
			}
			s.nothingStopped()
		})
	}

	devicesHere(t, true)
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
	askWith(t, true, strings.NewReader("no\n"))
	var out bytes.Buffer
	if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{}); err != nil || strings.Contains(out.String(), "(yes/no)") {
		t.Fatalf("an update on its release with the devices given answered %v, or asked:\n%s", err, out.String())
	}
}

// The devices an update writes are the ones it read when it began, which
// its offer showed: never read again at the write.
func TestTheUpdateWritesTheDevicesItShowed(t *testing.T) {
	for release, compose := range map[string]func(*testing.T) []byte{
		"switch":         shippedCompose,
		"on its release": func(t *testing.T) []byte { return switched(shippedCompose(t)) },
	} {
		t.Run(release, func(t *testing.T) {
			saved := machine.devices
			t.Cleanup(func() { machine.devices = saved })
			reads := 0
			machine.devices = func() bool { reads++; return reads == 1 }
			s := newUpdateScenario(t, compose(t), nil)
			out, err := s.run(context.Background())
			if err != nil {
				t.Fatalf("update: %v\n%s", err, out)
			}
			if !strings.Contains(out, devicesSignInAgain+"\n") {
				t.Errorf("the update did not say what giving the devices removes:\n%s", out)
			}
			devicesAre(t, "/dev/kvm", "/dev/net/tun")
			if reads != 1 {
				t.Errorf("the update read the machine's devices %d times, want once", reads)
			}
		})
	}
}

// cyfr up asks the running Locus keeper (`cyfr-locus wall`) after a confirmed
// start and warns whenever each person's programs run in Linux namespaces on
// the shared kernel (no_room or lacking) or when the keeper cannot be asked,
// independent of container logs or .env device settings, distinguishing
// programs from the reagent runner's own namespace, and saying nothing about
// running workloads before or on a refused start.
func TestUpWarnsWhenKeeperRunsProgramsInNamespaces(t *testing.T) {
	const (
		wantExploit  = "a namespace sandbox cannot defend against Linux kernel exploits"
		wantReagents = "Reagents always run in the runner's own namespace."
		wantNoRoom   = "not enough work-pool memory for a VM"
		wantLacking  = "KVM, /dev/net/tun, guest files, or guard support is unavailable"
		wantUnknown  = "Warning: cyfr could not ask the running Locus keeper whether each person's programs run in per-person VMs or in Linux namespaces on the shared kernel"
	)
	locusRunning := []access.Container{{Service: readerService, Name: "p-locus-1", State: "running"}}

	t.Run("WallGiven does not warn even when .env leaves devices empty", func(t *testing.T) {
		devicesHere(t, false)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(".env", scenarioEnv+deviceLines("", ""))
		s.engine.startReceipt = okReceipt("start")
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallGiven+"\n")
		var out bytes.Buffer
		if err := upSetUp(context.Background(), initOptions{noPull: true}, &out); err != nil {
			t.Fatalf("upSetUp failed: %v\n%s", err, out.String())
		}
		if strings.Contains(out.String(), wantExploit) || strings.Contains(out.String(), "Warning:") {
			t.Errorf("cyfr up with WallGiven unexpectedly warned:\n%s", out.String())
		}
		if !slices.ContainsFunc(s.log(), func(l string) bool { return strings.HasPrefix(l, "exec p-locus-1 cyfr-locus wall") }) {
			t.Errorf("cyfr up did not ask the running keeper:\n%s", strings.Join(s.log(), "\n"))
		}
	})

	t.Run("both devices passed and WallNoRoom warns on initial and later up independent of logs", func(t *testing.T) {
		devicesHere(t, true)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
		s.engine.startReceipt = okReceipt("start")
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallNoRoom+"\n")
		// Even with noisy or JSON container logs lacking any startup line,
		// repeated `cyfr up` asks the running keeper directly.
		s.answer("container-logs.out", `{"level":"info","msg":"ordinary activity"}`+"\n")
		for _, pass := range []string{"initial up", "later up after log activity"} {
			var out bytes.Buffer
			if err := upSetUp(context.Background(), initOptions{noPull: true}, &out); err != nil {
				t.Fatalf("%s failed: %v\n%s", pass, err, out.String())
			}
			got := out.String()
			if !strings.Contains(got, "CYFR is running.\nWarning: Locus is running each person's programs in Linux namespaces") ||
				!strings.Contains(got, wantNoRoom) || !strings.Contains(got, wantExploit) || !strings.Contains(got, wantReagents) {
				t.Errorf("%s with WallNoRoom printed:\n%s", pass, got)
			}
		}
		if slices.ContainsFunc(s.log(), func(l string) bool { return strings.HasPrefix(l, "logs ") }) {
			t.Errorf("cyfr up read container logs instead of asking cyfr-locus wall:\n%s", strings.Join(s.log(), "\n"))
		}
	})

	t.Run("both devices passed and WallLacking warns", func(t *testing.T) {
		devicesHere(t, true)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
		s.engine.startReceipt = okReceipt("start")
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallLacking+"\n")
		var out bytes.Buffer
		if err := upSetUp(context.Background(), initOptions{noPull: true}, &out); err != nil {
			t.Fatalf("upSetUp failed: %v\n%s", err, out.String())
		}
		got := out.String()
		if !strings.Contains(got, wantLacking) || !strings.Contains(got, wantExploit) || !strings.Contains(got, wantReagents) {
			t.Errorf("cyfr up with WallLacking printed:\n%s", got)
		}
	})

	t.Run("both devices passed and keeper cannot be asked says it could not find out", func(t *testing.T) {
		for name, setup := range map[string]func(*updateScenario){
			"wall subcommand fails": func(s *updateScenario) {
				s.engine.status = access.Status{Containers: locusRunning}
				s.answer("wall.exit", "1")
			},
			"older keeper without wall subcommand": func(s *updateScenario) {
				s.engine.status = access.Status{Containers: locusRunning}
				s.answer("wall.exit", "64")
			},
			"unexpected output": func(s *updateScenario) {
				s.engine.status = access.Status{Containers: locusRunning}
				s.answer("wall.out", "something-else\n")
			},
			"locus container not running": func(s *updateScenario) {
				s.engine.status = access.Status{Containers: []access.Container{{Service: readerService, Name: "p-locus-1", State: "exited"}}}
			},
			"no locus container observed": func(s *updateScenario) {
				s.engine.locusWallErr = errors.New("no running locus container")
			},
		} {
			t.Run(name, func(t *testing.T) {
				devicesHere(t, true)
				s := newUpdateScenario(t, shippedCompose(t), nil)
				s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
				s.engine.startReceipt = okReceipt("start")
				setup(s)
				var out bytes.Buffer
				if err := upSetUp(context.Background(), initOptions{noPull: true}, &out); err != nil {
					t.Fatalf("upSetUp failed: %v\n%s", err, out.String())
				}
				got := out.String()
				if !strings.Contains(got, "CYFR is running.\n"+wantUnknown) || !strings.Contains(got, wantExploit) || !strings.Contains(got, wantReagents) {
					t.Errorf("%s: cyfr up did not report that it could not ask the keeper:\n%s", name, got)
				}
			})
		}
	})

	t.Run("startedLocally with WallNoRoom still warns without claiming started", func(t *testing.T) {
		devicesHere(t, true)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(".env", scenarioEnv+deviceLines("/dev/kvm", "/dev/net/tun"))
		s.engine.startReceipt = startedLocalReceipt("start")
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallNoRoom+"\n")
		var out bytes.Buffer
		err := upSetUp(context.Background(), initOptions{noPull: true}, &out)
		if err == nil || ExitStatus(err) != exitStartedLocally {
			t.Fatalf("upSetUp answered %v (exit %d), want startedLocally", err, ExitStatus(err))
		}
		if !strings.Contains(out.String(), wantNoRoom) || !strings.Contains(out.String(), wantExploit) || strings.Contains(out.String(), "started") {
			t.Errorf("startedLocally with WallNoRoom printed:\n%s", out.String())
		}
	})

	t.Run("first run confirms start before warning", func(t *testing.T) {
		devicesHere(t, false)
		s := newFirstRunScenario(t)
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallLacking+"\n")
		out, err := firstUp(t, false)
		if err != nil {
			t.Fatalf("first run failed: %v\n%s", err, out)
		}
		if !strings.Contains(out, "CYFR is running.\nWarning: Locus is running each person's programs in Linux namespaces") ||
			!strings.Contains(out, wantLacking) || !strings.Contains(out, wantExploit) || !strings.Contains(out, wantReagents) {
			t.Errorf("first run without KVM printed:\n%s", out)
		}
	})

	t.Run("first run with WallGiven does not warn", func(t *testing.T) {
		devicesHere(t, true)
		s := newFirstRunScenario(t)
		s.engine.status = access.Status{Containers: locusRunning}
		s.answer("wall.out", access.WallGiven+"\n")
		out, err := firstUp(t, false)
		if err != nil {
			t.Fatalf("first run failed: %v\n%s", err, out)
		}
		if strings.Contains(out, wantExploit) || strings.Contains(out, "Warning:") {
			t.Errorf("first run with WallGiven unexpectedly warned:\n%s", out)
		}
	})

	t.Run("first run without compose file does not claim anything is running", func(t *testing.T) {
		devicesHere(t, false)
		newInitProject(t)
		forgetSetup(t)
		useRealEngine(t, &markedDocker{marks: map[string]string{}})
		out := runInitHere(t)
		if strings.Contains(out, wantExploit) || strings.Contains(out, "Warning:") {
			t.Errorf("initProject without start unexpectedly warned:\n%s", out)
		}
	})

	t.Run("refused start with lock held does not warn", func(t *testing.T) {
		devicesHere(t, false)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.holder = "update"
		var out bytes.Buffer
		err := upSetUp(context.Background(), initOptions{noPull: true}, &out)
		if err == nil {
			t.Fatal("expected upSetUp to fail when lock is held")
		}
		if strings.Contains(out.String(), wantExploit) || strings.Contains(out.String(), "Warning:") {
			t.Errorf("refused start unexpectedly warned:\n%s", out.String())
		}
	})

	t.Run("failed start does not warn", func(t *testing.T) {
		devicesHere(t, false)
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.engine.startErr = errors.New("start refused")
		var out bytes.Buffer
		err := upSetUp(context.Background(), initOptions{noPull: true}, &out)
		if err == nil {
			t.Fatal("expected upSetUp to fail when Start errors")
		}
		if strings.Contains(out.String(), wantExploit) || strings.Contains(out.String(), "Warning:") {
			t.Errorf("failed start unexpectedly warned:\n%s", out.String())
		}
	})
}
