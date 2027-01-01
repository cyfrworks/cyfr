// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"fmt"
	"io"

	"github.com/cyfr/codex/internal/access"
)

// vmDevice is a device a person's computer of their own runs through,
// which docker-compose.yml gives the Locus services from the .env setting
// env: path, the device's own, where this machine has both devices as such
// a computer needs them, and empty where it does not, which the container
// is given /dev/null for and the keeper reads as no device. The value is no
// preference: the first run (cyfr up) writes it for the CYFR it sets up, cyfr update and
// cyfr restore write it from what the machine has, and the commands that
// start the stack as .env stands refuse any other (refuseDevices).
type vmDevice struct{ env, path string }

var vmDevices = []vmDevice{
	{env: access.KVMSetting, path: "/dev/kvm"},
	{env: access.TunSetting, path: "/dev/net/tun"},
}

// machineDevices are the device settings as this machine gives them:
// each device's path where it has both (machine.devices), both empty
// where it lacks either.
func machineDevices() map[string]string {
	has := machine.devices()
	set := map[string]string{}
	for _, d := range vmDevices {
		set[d.env] = ""
		if has {
			set[d.env] = d.path
		}
	}
	return set
}

// noDevices are the device settings that give the Locus services none.
func noDevices() map[string]string {
	set := map[string]string{}
	for _, d := range vmDevices {
		set[d.env] = ""
	}
	return set
}

// passes is whether values, .env's as read, give the Locus services both
// devices: the keeper then runs each person's programs in a computer of
// their own wherever it can.
func passes(values map[string]string) bool {
	for _, d := range vmDevices {
		if values[d.env] != d.path {
			return false
		}
	}
	return true
}

// deviceEdits are the device settings values, .env's as read, do not hold
// as want gives them, each with the value it takes; an absent line reads
// as empty, as compose reads it.
func deviceEdits(values, want map[string]string) map[string]string {
	set := map[string]string{}
	for _, d := range vmDevices {
		if values[d.env] != want[d.env] {
			set[d.env] = want[d.env]
		}
	}
	return set
}

// newDevices are the device settings the first run gives the .env of the folder that
// e holds, whose project it makes: this machine's, unless Docker holds volumes of the project's
// name, which an earlier CYFR in this folder left and a person's data
// outlives (cyfr uninstall keeps them), or cannot say whether it does:
// their kept folders are a person's, and only the update that first gives
// the devices removes them, saying so first.
func newDevices(ctx context.Context, e stackEngine) map[string]string {
	want := machineDevices()
	if !passes(want) {
		return want
	}
	if volumes, err := e.Volumes(ctx); err != nil || len(volumes) > 0 {
		return noDevices()
	}
	return want
}

// What cyfr says of the devices. devicesSignInAgain is said, before
// anything changes, by the update that first gives the Locus services both
// devices, which only cyfr update does: the keeper then retires every
// folder kept before. devicesUpdateGives is said where this machine could
// run them and the command leaves them unpassed; devicesGone where an
// update or a restore takes them away, since the machine no longer has
// them, which removes nothing.
const (
	devicesSignInAgain = "This machine can run virtual machines. After this update, CYFR runs each person's programs in a small computer of their own whenever it can. The first time it does, it deletes the folder that each program has now, with its sign-in and everything it saved there. Each person then signs in to their programs again."
	devicesUpdateGives = "This machine can run each person's programs in a small computer of their own. `cyfr update` turns that on, and says first what it deletes."
)

// warnLocusWall asks the running Locus keeper which wall it uses for each
// person's programs after a confirmed start and warns whenever programs run in
// Linux namespaces on the shared kernel rather than per-person VMs, or when
// the keeper cannot be asked.
func warnLocusWall(ctx context.Context, e stackEngine, out io.Writer) {
	wall, err := e.LocusWall(ctx)
	if err != nil {
		fmt.Fprintln(out, "Warning: cyfr could not find out whether each person's programs run in a virtual machine of their own, or only in Linux sandboxes that share this machine's kernel. Sandboxes do not protect against flaws in the Linux kernel. Reagents always run in a sandbox.")
		return
	}
	switch wall {
	case access.WallGiven:
		return
	case access.WallNoRoom:
		fmt.Fprintln(out, "Warning: each person's programs run in Linux sandboxes that share this machine's kernel, and not in virtual machines, because there is not enough memory for one. Sandboxes do not protect against flaws in the Linux kernel. Reagents always run in a sandbox.")
	case access.WallLacking:
		fmt.Fprintln(out, "Warning: each person's programs run in Linux sandboxes that share this machine's kernel, and not in virtual machines, because this machine lacks something they need (KVM, /dev/net/tun or CYFR's own files for them). Sandboxes do not protect against flaws in the Linux kernel. Reagents always run in a sandbox.")
	default:
		fmt.Fprintln(out, "Warning: cyfr could not find out whether each person's programs run in a virtual machine of their own, or only in Linux sandboxes that share this machine's kernel. Sandboxes do not protect against flaws in the Linux kernel. Reagents always run in a sandbox.")
	}
}

// devicesGone is what an update or a restore, command, says as it takes
// the devices away from a .env that passed both, the machine no longer
// having them.
func devicesGone(command string) string {
	return "This machine no longer has what the small computers need, so after this " + command + " each person's programs run without them. A program whose folder was made in one does not start, and its folder cannot be reset, until this machine can run them again and you have run `cyfr update`."
}

// strayDevices are the device settings of values, .env's as read, that
// name anything but this machine's device (have, machineDevices): a device
// the machine lacks, or a value cyfr never writes. Docker refuses to start
// a container given a device the machine lacks.
func strayDevices(values, have map[string]string) []string {
	var stray []string
	for _, d := range vmDevices {
		if v := values[d.env]; v != "" && v != have[d.env] {
			stray = append(stray, d.env)
		}
	}
	return stray
}

// emptyStrayDevices empties every device setting of .env in the working
// directory, both together, where one is stray (strayDevices), and says so
// at once: as devicesGone where .env passed both devices this machine no
// longer has, otherwise, for each stray line, that cyfr emptied it. Taking
// the devices away removes nothing, so an update says it and asks nothing,
// and does it before its question and before any refusal, which would
// otherwise leave every start of the stack refused (refuseDevices). Only at
// a terminal or with --yes, as an update makes a change.
// have are this machine's devices as the update read them (machineDevices).
// It answers whether it emptied any.
// A failed write refuses ending on closing (unchanged).
func emptyStrayDevices(ctx context.Context, out io.Writer, o updateOptions, have map[string]string, closing string) (bool, error) {
	if !(o.yes || personAtTerminal()) || !access.HasComposeFile(".") {
		return false, nil
	}
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		// The update refuses a .env that does not read with its own sentence.
		return false, nil
	}
	if len(strayDevices(values, have)) == 0 {
		return false, nil
	}
	_, unlock, receipts, err := openLocked(ctx, "update", out)
	if err != nil {
		return false, err
	}
	defer unlock()
	if err := refuseUnfinished(receipts); err != nil {
		return false, err
	}
	env, values, err := readEnv()
	if err != nil {
		return false, nil
	}
	stray := strayDevices(values, have)
	if len(stray) == 0 {
		return false, nil
	}
	if err := env.edit(deviceEdits(values, noDevices()), nil); err != nil {
		return false, fmt.Errorf("The devices in .env that this machine does not have could not be removed (%v); %s", err, closing)
	}
	if passes(values) {
		fmt.Fprintln(out, devicesGone("update"))
		return true, nil
	}
	for _, env := range stray {
		fmt.Fprintf(out, "%s in .env named a device that this machine does not have, so cyfr cleared it.\n", env)
	}
	return true, nil
}

// refuseDevices refuses a .env in the working directory that names, at a
// device setting, anything but empty or its device's own path on a machine
// that has both devices, before anything is passed to Docker: Docker
// refuses to start a container given a device the machine lacks, and cyfr
// hands it none. command is the command the person ran, as they run it
// again (commandSaid). A .env that does not read is left to the command,
// which refuses it with its own sentence.
func refuseDevices(command string) error {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return nil
	}
	if stray := strayDevices(values, machineDevices()); len(stray) > 0 {
		return fmt.Errorf("%s in .env names a device that this machine does not have, so nothing was started. Run `cyfr update`, which corrects it, then run `%s` again", stray[0], command)
	}
	return nil
}
