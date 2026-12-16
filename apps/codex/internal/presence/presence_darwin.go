// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package presence

import (
	"context"
	"fmt"
	"runtime"
	"sync"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
)

// deviceOwner is LAPolicyDeviceOwnerAuthentication: Touch ID where the Mac
// has it and it is set up, the login password otherwise or at the person's
// choice.
const deviceOwner = 2

var frameworks = sync.OnceValue(func() error {
	for _, path := range []string{
		"/System/Library/Frameworks/Foundation.framework/Foundation",
		"/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication",
	} {
		if _, err := purego.Dlopen(path, purego.RTLD_LOCAL|purego.RTLD_NOW); err != nil {
			return fmt.Errorf("%w (%v)", ErrUnavailable, err)
		}
	}
	return nil
})

// asking runs use with a fresh LAContext, which ends with it.
func asking(use func(la objc.ID) error) error {
	if err := frameworks(); err != nil {
		return err
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	pool := objc.ID(objc.GetClass("NSAutoreleasePool")).Send(objc.RegisterName("new"))
	defer pool.Send(objc.RegisterName("drain"))
	la := objc.ID(objc.GetClass("LAContext")).Send(objc.RegisterName("new"))
	if la == 0 {
		return ErrUnavailable
	}
	defer la.Send(objc.RegisterName("release"))
	defer la.Send(objc.RegisterName("invalidate"))
	var why objc.ID
	if !objc.Send[bool](la, objc.RegisterName("canEvaluatePolicy:error:"), deviceOwner, &why) {
		return refusal(why)
	}
	return use(la)
}

func available() bool { return asking(func(objc.ID) error { return nil }) == nil }

func prove(ctx context.Context, reason string) error {
	return asking(func(la objc.ID) error {
		answered := make(chan error, 1)
		reply := objc.NewBlock(func(_ objc.Block, ok bool, why objc.ID) {
			if ok {
				answered <- nil
				return
			}
			answered <- refusal(why)
		})
		defer reply.Release()
		said := objc.ID(objc.GetClass("NSString")).Send(objc.RegisterName("stringWithUTF8String:"), reason)
		la.Send(objc.RegisterName("evaluatePolicy:localizedReason:reply:"), deviceOwner, said, reply)
		select {
		case err := <-answered:
			return err
		case <-ctx.Done():
			// Invalidated, the prompt goes and the block is answered.
			la.Send(objc.RegisterName("invalidate"))
			<-answered
			return ctx.Err()
		}
	})
}

// refusal reads an NSError of LocalAuthentication's: LAErrorAuthenticationFailed,
// UserCancel, UserFallback, SystemCancel and AppCancel are the person's or the
// prompt's end, and any other a Mac that could not ask.
func refusal(why objc.ID) error {
	if why == 0 {
		return ErrUnavailable
	}
	switch code := objc.Send[int](why, objc.RegisterName("code")); code {
	case -1, -2, -3, -4, -9:
		return ErrNotProved
	default:
		return fmt.Errorf("%w (LocalAuthentication %d)", ErrUnavailable, code)
	}
}
