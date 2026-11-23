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
extern char* za_call(const char* name, size_t name_len, const char* args, size_t args_len, size_t* out_len);
extern void za_free(char* ptr, size_t len);
*/
import "C"

import (
	"errors"
	"fmt"
	"reflect"
	"strings"
	"unsafe"
)

// PortError is an error returned by the Zig port.
type PortError struct{ Type, Message string }

func (e *PortError) Error() string { return e.Message }

func call(name string, args []any, out []any) error {
	parts := make([]string, len(args))
	for i, a := range args {
		parts[i] = Enc(reflect.ValueOf(a))
	}
	payload := "[" + strings.Join(parts, ",") + "]"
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
	ok := res["ok"]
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

func mustCall(name string, args []any, out []any) {
	if err := call(name, args, out); err != nil {
		panic(err.Error())
	}
}

// ---- generated functions
__FUNCS__
