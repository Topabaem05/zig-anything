// zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Typed Go functions with the original signatures that call the Zig port
// through its C ABI (za_call). An error from the port is returned as a Go
// error when the original returns one, and raised as a panic otherwise.
package zigport

/*
#cgo LDFLAGS: -L__LIBDIR__ -l__LIB_BASE__ -Wl,-rpath,__LIBDIR__
#include <stddef.h>
#include <stdlib.h>
#include <stdint.h>
extern char* za_call(const char* name, size_t name_len, const char* args, size_t args_len, size_t* out_len);
extern void za_free(char* ptr, size_t len);
extern int32_t za_call_id(uint32_t id, const char* args, uint32_t args_len, char* out, uint32_t out_cap);
extern uint32_t za_fetch_tagged(char* out, uint32_t out_cap);
extern uint32_t za_fn_count(void);
extern int32_t za_fn_name(uint32_t i, char* out, uint32_t cap);
extern void za_stats(uint64_t* out);
extern void za_stats_reset(void);
*/
import "C"

import (
	"errors"
	"fmt"
	"math"
	"reflect"
	"strings"
	"sync"
	"unsafe"
)

// PortError is an error returned by the Zig port.
type PortError struct{ Type, Message string }

func (e *PortError) Error() string { return e.Message }

var (
	idsOnce sync.Once
	ids     map[string]uint32
	bufPool = sync.Pool{New: func() any { b := make([]byte, 1<<16); return &b }}
)

// checkIDs maps function names to the library's indexes (za_fn_name), so
// calls can use za_call_id. A library without it keeps the za_call path.
func checkIDs() {
	n := uint32(C.za_fn_count())
	if int(n) != len(functionNames) {
		return
	}
	buf := make([]byte, 512)
	m := make(map[string]uint32, n)
	for i := uint32(0); i < n; i++ {
		l := C.za_fn_name(C.uint32_t(i), (*C.char)(unsafe.Pointer(&buf[0])), 512)
		if l < 0 || string(buf[:l]) != functionNames[i] {
			return
		}
		m[functionNames[i]] = i
	}
	ids = m
}

// callFast returns the tagged result ('o' + value or 'e' + error).
func callFast(id uint32, payload []byte) ([]byte, error) {
	bp := bufPool.Get().(*[]byte)
	defer bufPool.Put(bp)
	buf := *bp
	n := C.za_call_id(C.uint32_t(id), (*C.char)(unsafe.Pointer(&payload[0])), C.uint32_t(len(payload)), (*C.char)(unsafe.Pointer(&buf[0])), C.uint32_t(len(buf)))
	if n == math.MinInt32 {
		return nil, errors.New("zig-anything: za_call_id ran out of memory")
	}
	if n < 0 {
		buf = make([]byte, int(-n))
		n = C.int32_t(C.za_fetch_tagged((*C.char)(unsafe.Pointer(&buf[0])), C.uint32_t(len(buf))))
		if len(buf) <= 1<<24 {
			*bp = buf
		}
	}
	out := make([]byte, int(n))
	copy(out, buf[:n])
	return out, nil
}

func call(name string, args []any, out []any) error {
	parts := make([]string, len(args))
	for i, a := range args {
		parts[i] = Enc(reflect.ValueOf(a))
	}
	payload := "[" + strings.Join(parts, ",") + "]"
	idsOnce.Do(checkIDs)
	if id, ok := ids[name]; ok {
		data, err := callFast(id, []byte(payload))
		if err != nil {
			return err
		}
		x, err := Parse(data[1:])
		if err != nil {
			return err
		}
		if data[0] == 'o' {
			return decodeOut(name, x, out)
		}
		e, _ := x.(map[string]any)
		t, _ := e["type"].(string)
		m, _ := e["message"].(string)
		return &PortError{Type: t, Message: m}
	}
	cn := C.CString(name)
	defer C.free(unsafe.Pointer(cn))
	cp := C.CString(payload)
	defer C.free(unsafe.Pointer(cp))
	var n C.size_t
	p := C.za_call(cn, C.size_t(len(name)), cp, C.size_t(len(payload)), &n)
	if p == nil {
		return errors.New("zig-anything: za_call returned no result")
	}
	data := C.GoBytes(unsafe.Pointer(p), C.int(n))
	C.za_free(p, n)
	x, err := Parse(data)
	if err != nil {
		return err
	}
	res, _ := x.(map[string]any)
	if e, ok := res["err"].(map[string]any); ok {
		t, _ := e["type"].(string)
		m, _ := e["message"].(string)
		return &PortError{Type: t, Message: m}
	}
	return decodeOut(name, res["ok"], out)
}

func decodeOut(name string, ok any, out []any) error {
	if len(out) > 1 {
		tm, _ := ok.(map[string]any)
		items, _ := tm["$tuple"].([]any)
		if len(items) != len(out) {
			return fmt.Errorf("zig-anything: %s returned %d values, want %d", name, len(items), len(out))
		}
		for i, o := range out {
			v, err := Dec(items[i], reflect.TypeOf(o).Elem())
			if err != nil {
				return fmt.Errorf("zig-anything: %s result %d: %v", name, i, err)
			}
			reflect.ValueOf(o).Elem().Set(v)
		}
		return nil
	}
	if len(out) == 1 {
		v, err := Dec(ok, reflect.TypeOf(out[0]).Elem())
		if err != nil {
			return fmt.Errorf("zig-anything: %s result: %v", name, err)
		}
		reflect.ValueOf(out[0]).Elem().Set(v)
	}
	return nil
}

// ZaStats returns the port's native memory counters: calls, allocations,
// bytes allocated, live bytes, peak live bytes. Used by `zig-anything bench`.
func ZaStats() [5]uint64 {
	var s [5]C.uint64_t
	C.za_stats(&s[0])
	var out [5]uint64
	for i, v := range s {
		out[i] = uint64(v)
	}
	return out
}

// ZaStatsReset frees this thread's scratch memory and starts a new
// measurement (za_stats_reset).
func ZaStatsReset() { C.za_stats_reset() }

func mustCall(name string, args []any, out []any) {
	if err := call(name, args, out); err != nil {
		panic(err.Error())
	}
}

// ---- generated functions
__FUNCS__
