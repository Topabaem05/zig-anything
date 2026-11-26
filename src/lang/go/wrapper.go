// zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
//
// Typed Go functions with the original signatures that call the Zig port
// through its C ABI. Numbers, bools, strings and lists of them cross typed
// (za_call_v, arguments in a reused C buffer); other values as codec JSON
// (za_call_id). Both give the same results and errors. An error from the
// port is returned as a Go error when the original returns one, and raised
// as a panic otherwise. ZIG_ANYTHING_TYPED=0 keeps every call on JSON.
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
typedef struct { uint32_t tag; uint32_t pad; uint64_t a; uint64_t n; } ZaArg;
extern int32_t za_call_v(uint32_t id, const ZaArg* args, uint32_t n, ZaArg* out);
*/
import "C"

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"reflect"
	"runtime"
	"strconv"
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

// ---- typed calls (za_call_v)

// zaBuf is C memory for one call's arguments (n ZaArg, the result ZaArg,
// then text and number lists): no Go pointers cross to C.
type zaBuf struct {
	p   unsafe.Pointer
	cap uintptr
	off uintptr
	n   int
}

var (
	zaBufs    = sync.Pool{New: func() any { return newZaBuf() }}
	typedOnce sync.Once
	typedOK   bool
)

func newZaBuf() *zaBuf {
	b := &zaBuf{}
	runtime.SetFinalizer(b, func(b *zaBuf) {
		if b.p != nil {
			C.free(b.p)
		}
	})
	return b
}

// zaTyped is true when calls may use za_call_v: the library's function
// order matched and ZIG_ANYTHING_TYPED is not 0.
func zaTyped() bool {
	typedOnce.Do(func() {
		idsOnce.Do(checkIDs)
		typedOK = ids != nil && os.Getenv("ZIG_ANYTHING_TYPED") != "0"
	})
	return typedOK
}

// zaGet returns a buffer for n arguments and `data` bytes of text and lists.
func zaGet(n int, data int) *zaBuf {
	b := zaBufs.Get().(*zaBuf)
	need := uintptr(24*(n+1) + data)
	if need > b.cap {
		if b.p != nil {
			C.free(b.p)
		}
		c := need
		if c < 4096 {
			c = 4096
		}
		b.p = C.malloc(C.size_t(c))
		b.cap = c
	}
	b.n = n
	b.off = uintptr(24 * (n + 1))
	return b
}

func zaPut(b *zaBuf) { zaBufs.Put(b) }

func (b *zaBuf) arg(i int) *C.ZaArg { return (*C.ZaArg)(unsafe.Add(b.p, 24*i)) }
func (b *zaBuf) out() *C.ZaArg      { return b.arg(b.n) }

func (b *zaBuf) setBool(a *C.ZaArg, v bool) {
	a.tag, a.a = 1, 0
	if v {
		a.a = 1
	}
}
func (b *zaBuf) setInt(a *C.ZaArg, v int64)    { a.tag, a.a = 2, C.uint64_t(v) }
func (b *zaBuf) setUint(a *C.ZaArg, v uint64)  { a.tag, a.a = 3, C.uint64_t(v) }
func (b *zaBuf) setF64(a *C.ZaArg, v float64)  { a.tag, a.a = 4, C.uint64_t(math.Float64bits(v)) }
func (b *zaBuf) data(n int) unsafe.Pointer {
	b.off = (b.off + 7) &^ 7
	p := unsafe.Add(b.p, b.off)
	b.off += uintptr(n)
	return p
}
func (b *zaBuf) setStr(a *C.ZaArg, s string) {
	p := b.data(len(s))
	copy(unsafe.Slice((*byte)(p), len(s)), s)
	a.tag, a.a, a.n = 5, C.uint64_t(uintptr(p)), C.uint64_t(len(s))
}
func (b *zaBuf) setF64s(a *C.ZaArg, xs []float64) {
	p := b.data(8 * len(xs))
	copy(unsafe.Slice((*float64)(p), len(xs)), xs)
	a.tag, a.a, a.n = 8, C.uint64_t(uintptr(p)), C.uint64_t(len(xs))
}
func zaSetInts[T ~int | ~int64 | ~int32 | ~int16 | ~int8](b *zaBuf, a *C.ZaArg, xs []T) {
	p := b.data(8 * len(xs))
	d := unsafe.Slice((*int64)(p), len(xs))
	for i, x := range xs {
		d[i] = int64(x)
	}
	a.tag, a.a, a.n = 9, C.uint64_t(uintptr(p)), C.uint64_t(len(xs))
}
func (b *zaBuf) setStrs(a *C.ZaArg, ss []string) {
	p := b.data(24 * len(ss))
	items := unsafe.Slice((*C.ZaArg)(p), len(ss))
	for i, s := range ss {
		b.setStr(&items[i], s)
	}
	a.tag, a.a, a.n = 7, C.uint64_t(uintptr(p)), C.uint64_t(len(ss))
}

// zaStrsSize is the buffer space setStrs needs.
func zaStrsSize(ss []string) int {
	n := 8 + 24*len(ss)
	for _, s := range ss {
		n += len(s) + 7
	}
	return n
}

func (b *zaBuf) call(id uint32) int32 {
	return int32(C.za_call_v(C.uint32_t(id), b.arg(0), C.uint32_t(b.n), b.out()))
}

// Direct conversions of a typed result, exactly as Dec converts the JSON
// value of it; false sends the result through the general path.
func zaI64(r *C.ZaArg, bits int) (int64, bool) {
	var v int64
	switch r.tag {
	case 2:
		v = int64(r.a)
	case 3:
		if uint64(r.a) > math.MaxInt64 {
			return 0, false
		}
		v = int64(r.a)
	default:
		return 0, false
	}
	if bits < 64 && (v < -(1<<(bits-1)) || v >= 1<<(bits-1)) {
		return 0, false
	}
	return v, true
}

func zaU64(r *C.ZaArg, bits int) (uint64, bool) {
	var v uint64
	switch r.tag {
	case 3:
		v = uint64(r.a)
	case 2:
		if int64(r.a) < 0 {
			return 0, false
		}
		v = uint64(r.a)
	default:
		return 0, false
	}
	if bits < 64 && v >= 1<<bits {
		return 0, false
	}
	return v, true
}

func zaF64(r *C.ZaArg) (float64, bool) {
	switch r.tag {
	case 4:
		f := math.Float64frombits(uint64(r.a))
		if math.IsNaN(f) {
			return math.NaN(), true
		}
		return f, true
	case 2:
		return float64(int64(r.a)), true
	case 3:
		return float64(uint64(r.a)), true
	}
	return 0, false
}

func zaBool(r *C.ZaArg) (bool, bool) { return r.a != 0, r.tag == 1 }

func zaStr(r *C.ZaArg) (string, bool) {
	if r.tag != 5 {
		return "", false
	}
	return C.GoStringN((*C.char)(unsafe.Pointer(uintptr(r.a))), C.int(r.n)), true
}

// zaAny is the JSON value (Parse) that the codec text of a typed result
// would have given.
func zaAny(r *C.ZaArg) any {
	switch r.tag {
	case 1:
		return r.a != 0
	case 2:
		return json.Number(strconv.FormatInt(int64(r.a), 10))
	case 3:
		return json.Number(strconv.FormatUint(uint64(r.a), 10))
	case 4:
		f := math.Float64frombits(uint64(r.a))
		switch {
		case math.IsNaN(f):
			return map[string]any{"$nan": json.Number("1")}
		case math.IsInf(f, 1):
			return map[string]any{"$inf": json.Number("1")}
		case math.IsInf(f, -1):
			return map[string]any{"$inf": json.Number("-1")}
		case f == 0 && math.Signbit(f):
			return map[string]any{"$negzero": json.Number("1")}
		}
		s := strconv.FormatFloat(f, 'g', -1, 64)
		if !strings.ContainsAny(s, ".e") {
			s += ".0"
		}
		return json.Number(s)
	case 5:
		s, _ := zaStr(r)
		return s
	case 7, 10:
		items := zaItems(r)
		xs := make([]any, len(items))
		for i := range items {
			xs[i] = zaAny(&items[i])
		}
		if r.tag == 10 {
			return map[string]any{"$tuple": xs}
		}
		return xs
	}
	return nil
}

// zaItems are the items of a list or tuple result.
func zaItems(r *C.ZaArg) []C.ZaArg {
	if r.n == 0 {
		return nil
	}
	return unsafe.Slice((*C.ZaArg)(unsafe.Pointer(uintptr(r.a))), int(r.n))
}

// finish handles every outcome but code 3 (the caller then uses the JSON
// path) and gives the buffer back.
func (b *zaBuf) finish(rc int32, name string, out []any) error {
	defer zaPut(b)
	r := b.out()
	switch rc {
	case 0:
		return decodeOut(name, zaAny(r), out)
	case 1, 2:
		data := C.GoBytes(unsafe.Pointer(uintptr(r.a)), C.int(r.n))
		x, err := Parse(data)
		if err != nil {
			return err
		}
		if rc == 2 {
			return decodeOut(name, x, out)
		}
		e, _ := x.(map[string]any)
		t, _ := e["type"].(string)
		m, _ := e["message"].(string)
		return &PortError{Type: t, Message: m}
	}
	return errors.New("zig-anything: za_call_v ran out of memory")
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
