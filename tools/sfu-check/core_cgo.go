// SPDX-License-Identifier: AGPL-3.0-only

//go:build cgo

package main

// The Antenna core in this process (D-203): `libantenna_mobile` loaded with dlopen, its C ABI (crates/antenna-mobile,
// ffi.rs) called directly, so a participant's frame keys never leave the process that holds the group's MLS state,
// exactly as on the phone. Control lines go over in-process connections.

/*
#cgo LDFLAGS: -ldl
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>

typedef void (*on_data_fn)(int64_t, uint8_t *, int64_t);
typedef int32_t (*start_fn)(const char *, const char *, const char *, const char *, on_data_fn);
typedef int64_t (*open_fn)(void);
typedef int32_t (*write_fn)(int64_t, const uint8_t *, int64_t);
typedef void (*free_fn)(uint8_t *, int64_t);
typedef int32_t (*stop_fn)(void);
typedef int64_t (*key_fn)(const char *, uint64_t, uint32_t, uint64_t, uint8_t *, int64_t);
typedef int64_t (*err_fn)(uint8_t *, int64_t);

extern void goOnData(int64_t, uint8_t *, int64_t);
static void on_data(int64_t c, uint8_t *b, int64_t n) { goOnData(c, b, n); }

static void *lib;
static start_fn p_start; static open_fn p_open; static write_fn p_write; static free_fn p_free;
static stop_fn p_stop; static key_fn p_key; static err_fn p_err;

static int core_load(const char *path) {
  lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!lib) return -1;
  p_start = (start_fn)dlsym(lib, "antenna_mobile_start");
  p_open = (open_fn)dlsym(lib, "antenna_mobile_open");
  p_write = (write_fn)dlsym(lib, "antenna_mobile_write");
  p_free = (free_fn)dlsym(lib, "antenna_mobile_free");
  p_stop = (stop_fn)dlsym(lib, "antenna_mobile_stop");
  p_key = (key_fn)dlsym(lib, "antenna_mobile_group_call_key");
  p_err = (err_fn)dlsym(lib, "antenna_mobile_last_error");
  return (p_start && p_open && p_write && p_free && p_stop && p_key && p_err) ? 0 : -2;
}
static int32_t core_start(const char *d, const char *l, const char *r) { return p_start(d, l, r, NULL, on_data); }
static int64_t core_open(void) { return p_open(); }
static int32_t core_write(int64_t c, const uint8_t *b, int64_t n) { return p_write(c, b, n); }
static void core_free(uint8_t *b, int64_t n) { p_free(b, n); }
static int32_t core_stop(void) { return p_stop(); }
static int64_t core_key(const char *g, uint64_t e, uint32_t i, uint64_t c, uint8_t *o, int64_t n) {
  return p_key(g, e, i, c, o, n);
}
static int64_t core_err(uint8_t *b, int64_t n) { return p_err(b, n); }
*/
import "C"

import (
	"errors"
	"fmt"
	"sync"
	"unsafe"
)

var (
	coreMu    sync.Mutex
	coreConns = map[int64]chan []byte{}
)

//export goOnData
func goOnData(conn C.int64_t, b *C.uint8_t, n C.int64_t) {
	var data []byte
	if n > 0 && b != nil {
		data = C.GoBytes(unsafe.Pointer(b), C.int(n))
		C.core_free(b, n)
	}
	coreMu.Lock()
	ch := coreConns[int64(conn)]
	coreMu.Unlock()
	if ch == nil {
		return
	}
	if data == nil {
		close(ch)
		coreMu.Lock()
		delete(coreConns, int64(conn))
		coreMu.Unlock()
		return
	}
	ch <- data
}

type inProcessCore struct{}

func loadCore(lib, dataDir, linksDir, relay string) (coreAPI, error) {
	cl := C.CString(lib)
	defer C.free(unsafe.Pointer(cl))
	if rc := C.core_load(cl); rc != 0 {
		return nil, fmt.Errorf("core: could not load %s (%d)", lib, int(rc))
	}
	d, l, r := C.CString(dataDir), C.CString(linksDir), C.CString(relay)
	defer C.free(unsafe.Pointer(d))
	defer C.free(unsafe.Pointer(l))
	defer C.free(unsafe.Pointer(r))
	if rc := C.core_start(d, l, r); rc != 0 {
		buf := make([]byte, 512)
		n := C.core_err((*C.uint8_t)(unsafe.Pointer(&buf[0])), C.int64_t(len(buf)))
		return nil, fmt.Errorf("core: start %d: %s", int(rc), string(buf[:min(int(n), len(buf))]))
	}
	return inProcessCore{}, nil
}

func (inProcessCore) open() (int64, <-chan []byte, error) {
	ch := make(chan []byte, 256)
	coreMu.Lock()
	id := int64(C.core_open())
	if id > 0 {
		coreConns[id] = ch
	}
	coreMu.Unlock()
	if id <= 0 {
		return 0, nil, errors.New("core: no connection")
	}
	return id, ch, nil
}

func (inProcessCore) write(conn int64, b []byte) error {
	if len(b) == 0 {
		return nil
	}
	if rc := C.core_write(C.int64_t(conn), (*C.uint8_t)(unsafe.Pointer(&b[0])), C.int64_t(len(b))); rc != 0 {
		return fmt.Errorf("core: write %d", int(rc))
	}
	return nil
}

func (inProcessCore) groupCallKey(group string, epoch uint64, index uint32, ctx uint64) ([]byte, error) {
	g := C.CString(group)
	defer C.free(unsafe.Pointer(g))
	out := make([]byte, 64)
	n := C.core_key(g, C.uint64_t(epoch), C.uint32_t(index), C.uint64_t(ctx), (*C.uint8_t)(unsafe.Pointer(&out[0])), C.int64_t(len(out)))
	if n <= 0 {
		buf := make([]byte, 128)
		m := C.core_err((*C.uint8_t)(unsafe.Pointer(&buf[0])), C.int64_t(len(buf)))
		return nil, fmt.Errorf("core: no key (%d: %s)", int64(n), string(buf[:min(int(m), len(buf))]))
	}
	return out[:n], nil
}

func (inProcessCore) stop() { C.core_stop() }
