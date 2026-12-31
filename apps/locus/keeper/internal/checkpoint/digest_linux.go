// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package checkpoint

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"sync"

	"golang.org/x/sys/unix"
)

// chunkBytes is the grid a file is digested by.
const chunkBytes = 1 << 20

// digesters bounds the processors one digest takes.
const digesters = 4

// Digest is what the open file f holds, whatever of it the volume keeps: a
// sha256 over its size and, in order, each chunk of the grid that is not all
// zeros, by its number and its own sha256. A hole and zeros written are the
// same bytes to whoever reads the file, so they are the same digest, and a disk
// of 64 GiB costs what was written to it. With trim, chunks found all zeros are
// given back to the volume, which changes nothing of what the file holds. A file
// of more than most bytes is refused before anything is held for it, and one
// whose size changes meanwhile is no digest of anything. It ends with ctx's
// error once ctx has.
func Digest(ctx context.Context, f *os.File, most int64, trim bool) (string, error) {
	return digestOf(ctx, f, most, trim)
}

// file is what a digest needs of an open one.
type file interface {
	io.ReaderAt
	Stat() (os.FileInfo, error)
	Fd() uintptr
	Name() string
}

func digestOf(ctx context.Context, f file, most int64, trim bool) (string, error) {
	if err := context.Cause(ctx); err != nil {
		return "", err
	}
	info, err := f.Stat()
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s is no regular file", f.Name())
	}
	size := info.Size()
	if size > most {
		return "", fmt.Errorf("%s is %d bytes, more than the %d it may be", f.Name(), size, most)
	}
	chunks := (size + chunkBytes - 1) / chunkBytes
	sums := make([][sha256.Size]byte, chunks)
	held := make([]bool, chunks)
	ctx, stop := context.WithCancelCause(ctx)
	defer stop(nil)
	next := make(chan int64)
	var work sync.WaitGroup
	for range min(digesters, runtime.NumCPU()) {
		work.Add(1)
		go func() {
			defer work.Done()
			buf, zeros := make([]byte, chunkBytes), make([]byte, chunkBytes)
			for i := range next {
				if ctx.Err() != nil {
					return
				}
				at := i * chunkBytes
				n := min(chunkBytes, size-at)
				// Less than was asked for is the file's end moved: what the
				// buffer holds past it is another chunk's.
				if read, err := f.ReadAt(buf[:n], at); err != nil || int64(read) != n {
					stop(fmt.Errorf("reading %s: %d bytes of %d at %d: %w", f.Name(), read, n, at, err))
					continue
				}
				if !bytes.Equal(buf[:n], zeros[:n]) {
					sums[i], held[i] = sha256.Sum256(buf[:n]), true
				} else if trim {
					if err := unix.Fallocate(int(f.Fd()), unix.FALLOC_FL_PUNCH_HOLE|unix.FALLOC_FL_KEEP_SIZE, at, n); err != nil && !errors.Is(err, unix.EOPNOTSUPP) {
						stop(fmt.Errorf("trimming %s: %w", f.Name(), err))
					}
				}
			}
		}()
	}
	feed := func() error {
		for at := int64(0); at < size; {
			if err := context.Cause(ctx); err != nil {
				return err
			}
			// From the next byte the volume keeps anything of, on.
			data, err := unix.Seek(int(f.Fd()), at, unix.SEEK_DATA)
			if errors.Is(err, unix.ENXIO) {
				return nil
			}
			if err != nil {
				return fmt.Errorf("the extents of %s: %w", f.Name(), err)
			}
			// Past the size it had is no chunk of it: it has grown since.
			if data < at || data >= size {
				return fmt.Errorf("%s was %d bytes and has something at %d", f.Name(), size, data)
			}
			i := data / chunkBytes
			select {
			case next <- i:
			case <-ctx.Done():
				return context.Cause(ctx)
			}
			at = (i + 1) * chunkBytes
		}
		return nil
	}
	err = feed()
	close(next)
	work.Wait()
	if err == nil {
		err = context.Cause(ctx)
	}
	if err != nil {
		return "", err
	}
	if info, err = f.Stat(); err != nil {
		return "", err
	}
	if info.Size() != size {
		return "", fmt.Errorf("%s was %d bytes and is %d", f.Name(), size, info.Size())
	}
	all := sha256.New()
	_, _ = io.WriteString(all, "cyfr sparse file 1\n")
	number := func(n int64) {
		var b [8]byte
		binary.BigEndian.PutUint64(b[:], uint64(n))
		_, _ = all.Write(b[:])
	}
	number(size)
	for i, sum := range sums {
		if held[i] {
			number(int64(i))
			_, _ = all.Write(sum[:])
		}
	}
	return hex.EncodeToString(all.Sum(nil)), nil
}
