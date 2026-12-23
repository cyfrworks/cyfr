// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package presence

import (
	"context"
	"fmt"
	"os"
	"runtime"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	combase = windows.NewLazySystemDLL("combase.dll")
	user32  = windows.NewLazySystemDLL("user32.dll")

	roInitialize           = combase.NewProc("RoInitialize")
	roUninitialize         = combase.NewProc("RoUninitialize")
	roGetActivationFactory = combase.NewProc("RoGetActivationFactory")
	windowsCreateString    = combase.NewProc("WindowsCreateString")
	windowsDeleteString    = combase.NewProc("WindowsDeleteString")
	peekMessage            = user32.NewProc("PeekMessageW")
	translateMessage       = user32.NewProc("TranslateMessage")
	dispatchMessage        = user32.NewProc("DispatchMessageW")

	// IUserConsentVerifierStatics and IUserConsentVerifierInterop.
	iidStatics = windows.GUID{Data1: 0xaf4f3f91, Data2: 0x564c, Data3: 0x4ddc, Data4: [8]byte{0xb8, 0xb5, 0x97, 0x34, 0x47, 0x62, 0x7c, 0x65}}
	iidInterop = windows.GUID{Data1: 0x39e050c3, Data2: 0x4e74, Data3: 0x441a, Data4: [8]byte{0x8d, 0xc0, 0xb8, 0x11, 0x04, 0xdf, 0x94, 0x9c}}
	// IAsyncOperation<UserConsentVerificationResult>, derived from its WinRT type signature.
	iidVerification = windows.GUID{Data1: 0xfd596ffd, Data2: 0x2318, Data3: 0x558f, Data4: [8]byte{0x9d, 0xbe, 0xd2, 0x1d, 0xf4, 0x37, 0x64, 0xa5}}
	iidAsyncInfo    = windows.GUID{Data1: 0x00000036, Data4: [8]byte{0xc0, 0, 0, 0, 0, 0, 0, 0x46}}
)

// Where each method stands in its interface's table, IUnknown's and
// IInspectable's first.
const (
	queryInterface        = 0
	release               = 2
	checkAvailability     = 6 // IUserConsentVerifierStatics
	requestForWindow      = 6 // IUserConsentVerifierInterop
	asyncStatus           = 7 // IAsyncInfo
	asyncErrorCode        = 8
	asyncCancel           = 9
	getResults            = 8 // IAsyncOperation
	singleThreaded        = 0
	availabilityAnswer    = 10 * time.Second
	verified, deviceBusy  = 0, 4
	asyncStarted          = 0
	asyncCompleted        = 1
	asyncCanceled         = 2
	verifierClass         = "Windows.Security.Credentials.UI.UserConsentVerifier"
	resultRetriesExceeded = 5
	resultCanceled        = 6
)

type comObject struct{ vtable *[10]uintptr }

// call calls o's method. A pointer among args is held on the heap until it
// returns (uintptrescapes), as Proc.Call holds its own: on the stack, which
// can move as the call is made, the method would write its answer where the
// caller no longer reads.
//
//go:uintptrescapes
func (o *comObject) call(method int, args ...uintptr) error {
	hr, _, _ := syscall.SyscallN(o.vtable[method], append([]uintptr{uintptr(unsafe.Pointer(o))}, args...)...)
	return hresult(hr)
}

func (o *comObject) release() { _ = o.call(release) }

func hresult(hr uintptr) error {
	if int32(hr) >= 0 {
		return nil
	}
	return fmt.Errorf("%w (0x%08x)", ErrUnavailable, uint32(hr))
}

// withVerifier runs use with the verifier's factory as the interface iid, on
// a thread of its own apartment.
func withVerifier(iid *windows.GUID, use func(*comObject) error) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if hr, _, _ := roInitialize.Call(singleThreaded); int32(hr) < 0 {
		return hresult(hr)
	}
	defer roUninitialize.Call()
	return withString(verifierClass, func(name uintptr) error {
		var verifier *comObject
		if hr, _, _ := roGetActivationFactory.Call(name, uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(&verifier))); int32(hr) < 0 {
			return hresult(hr)
		}
		defer verifier.release()
		return use(verifier)
	})
}

func withString(s string, use func(uintptr) error) error {
	text, err := windows.UTF16FromString(s)
	if err != nil {
		return err
	}
	var h uintptr
	if hr, _, _ := windowsCreateString.Call(uintptr(unsafe.Pointer(&text[0])), uintptr(len(text)-1), uintptr(unsafe.Pointer(&h))); int32(hr) < 0 {
		return hresult(hr)
	}
	defer windowsDeleteString.Call(h)
	return use(h)
}

func available() bool {
	ctx, cancel := context.WithTimeout(context.Background(), availabilityAnswer)
	defer cancel()
	return withVerifier(&iidStatics, func(v *comObject) error {
		var operation *comObject
		if err := v.call(checkAvailability, uintptr(unsafe.Pointer(&operation))); err != nil {
			return err
		}
		defer operation.release()
		// Available, or busy with another prompt: Windows Hello is set up.
		answer, err := await(ctx, operation)
		if err == nil && answer != verified && answer != deviceBusy {
			err = ErrUnavailable
		}
		return err
	}) == nil
}

func prove(ctx context.Context, reason string) error {
	// The prompt belongs to the app's window the person pressed in: the
	// one in front, which is this process's parent's. Asked while any other
	// program is in front, it asks nothing.
	window := windows.GetForegroundWindow()
	var pid uint32
	if _, err := windows.GetWindowThreadProcessId(window, &pid); err != nil || int(pid) != os.Getppid() {
		return fmt.Errorf("%w (the CYFR app is not in front)", ErrUnavailable)
	}
	return withVerifier(&iidInterop, func(v *comObject) error {
		return withString("CYFR is trying to "+reason+".", func(message uintptr) error {
			var operation *comObject
			if err := v.call(requestForWindow, uintptr(window), message,
				uintptr(unsafe.Pointer(&iidVerification)), uintptr(unsafe.Pointer(&operation))); err != nil {
				return err
			}
			defer operation.release()
			answer, err := await(ctx, operation)
			switch {
			case err != nil:
				return err
			case answer == verified:
				return nil
			case answer == resultRetriesExceeded || answer == resultCanceled:
				return ErrNotProved
			default:
				return fmt.Errorf("%w (Windows Hello %d)", ErrUnavailable, answer)
			}
		})
	})
}

// await is operation's result, its thread's messages pumped meanwhile; with
// ctx ended the operation is cancelled.
func await(ctx context.Context, operation *comObject) (int32, error) {
	var info *comObject
	if err := operation.call(queryInterface, uintptr(unsafe.Pointer(&iidAsyncInfo)), uintptr(unsafe.Pointer(&info))); err != nil {
		return 0, err
	}
	defer info.release()
	for {
		var status int32
		if err := info.call(asyncStatus, uintptr(unsafe.Pointer(&status))); err != nil {
			return 0, err
		}
		switch status {
		case asyncStarted:
			pumpMessages()
			if err := ctx.Err(); err != nil {
				_ = info.call(asyncCancel)
				return 0, err
			}
			time.Sleep(20 * time.Millisecond)
		case asyncCompleted:
			var result int32
			err := operation.call(getResults, uintptr(unsafe.Pointer(&result)))
			return result, err
		case asyncCanceled:
			return 0, ErrNotProved
		default:
			var code uint32
			_ = info.call(asyncErrorCode, uintptr(unsafe.Pointer(&code)))
			return 0, fmt.Errorf("%w (0x%08x)", ErrUnavailable, code)
		}
	}
}

func pumpMessages() {
	var message struct {
		hwnd           uintptr
		message        uint32
		wParam, lParam uintptr
		time           uint32
		x, y           int32
		private        uint32
	}
	const remove = 1
	for {
		if pending, _, _ := peekMessage.Call(uintptr(unsafe.Pointer(&message)), 0, 0, 0, remove); pending == 0 {
			return
		}
		translateMessage.Call(uintptr(unsafe.Pointer(&message)))
		dispatchMessage.Call(uintptr(unsafe.Pointer(&message)))
	}
}
