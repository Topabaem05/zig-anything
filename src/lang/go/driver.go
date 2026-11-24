// zig-anything Go codec and driver loop (package __PKG__). Generated; do not edit.
//
// Values use the zig-anything codec: JSON plus {"$nan":1}, {"$inf":±1},
// {"$negzero":1}, {"$int":"..."} (beyond 2^53), {"$bytes":"base64"} and
// {"$tuple":[...]} for several results.
package __PKG__

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

const safeInt = 1 << 53

// Enc writes v in the codec.
func Enc(v reflect.Value) string {
	if !v.IsValid() {
		return "null"
	}
	switch v.Kind() {
	case reflect.Interface, reflect.Pointer:
		if v.IsNil() {
			return "null"
		}
		return Enc(v.Elem())
	case reflect.Bool:
		if v.Bool() {
			return "true"
		}
		return "false"
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		i := v.Int()
		if i > safeInt || i < -safeInt {
			return `{"$int":"` + strconv.FormatInt(i, 10) + `"}`
		}
		return strconv.FormatInt(i, 10)
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64, reflect.Uintptr:
		u := v.Uint()
		if u > safeInt {
			return `{"$int":"` + strconv.FormatUint(u, 10) + `"}`
		}
		return strconv.FormatUint(u, 10)
	case reflect.Float32, reflect.Float64:
		f := v.Float()
		switch {
		case math.IsNaN(f):
			return `{"$nan":1}`
		case math.IsInf(f, 1):
			return `{"$inf":1}`
		case math.IsInf(f, -1):
			return `{"$inf":-1}`
		case f == 0 && math.Signbit(f):
			return `{"$negzero":1}`
		}
		s := strconv.FormatFloat(f, 'g', -1, 64)
		if !strings.ContainsAny(s, ".e") {
			s += ".0"
		}
		return s
	case reflect.String:
		s := v.String()
		if !utf8.ValidString(s) {
			return `{"$bytes":"` + base64.StdEncoding.EncodeToString([]byte(s)) + `"}`
		}
		b, _ := json.Marshal(s)
		return string(b)
	case reflect.Slice, reflect.Array:
		if v.Kind() == reflect.Slice && v.Type().Elem().Kind() == reflect.Uint8 {
			return `{"$bytes":"` + base64.StdEncoding.EncodeToString(v.Bytes()) + `"}`
		}
		parts := make([]string, v.Len())
		for i := range parts {
			parts[i] = Enc(v.Index(i))
		}
		return "[" + strings.Join(parts, ",") + "]"
	case reflect.Map:
		keys := v.MapKeys()
		sort.Slice(keys, func(i, j int) bool { return fmt.Sprint(keys[i]) < fmt.Sprint(keys[j]) })
		parts := make([]string, len(keys))
		for i, k := range keys {
			kb, _ := json.Marshal(fmt.Sprint(k))
			parts[i] = string(kb) + ":" + Enc(v.MapIndex(k))
		}
		return "{" + strings.Join(parts, ",") + "}"
	case reflect.Struct:
		var parts []string
		for i := 0; i < v.NumField(); i++ {
			f := v.Type().Field(i)
			if !f.IsExported() {
				continue
			}
			kb, _ := json.Marshal(f.Name)
			parts = append(parts, string(kb)+":"+Enc(v.Field(i)))
		}
		return "{" + strings.Join(parts, ",") + "}"
	}
	b, _ := json.Marshal(fmt.Sprint(v.Interface()))
	return `{"$repr":` + string(b) + `}`
}

func marker(m map[string]any, key string) (any, bool) {
	if len(m) != 1 {
		return nil, false
	}
	x, ok := m[key]
	return x, ok
}

var errType = errors.New("type mismatch")

// Dec converts a decoded JSON value (UseNumber) into type t.
func Dec(x any, t reflect.Type) (reflect.Value, error) {
	out := reflect.New(t).Elem()
	m, isMap := x.(map[string]any)
	switch t.Kind() {
	case reflect.Bool:
		b, ok := x.(bool)
		if !ok {
			return out, errType
		}
		out.SetBool(b)
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		var s string
		if n, ok := x.(json.Number); ok {
			s = n.String()
		} else if v, ok := marker(m, "$int"); isMap && ok {
			s, _ = v.(string)
		} else {
			return out, errType
		}
		i, err := strconv.ParseInt(s, 10, 64)
		if err != nil || out.OverflowInt(i) {
			return out, errType
		}
		out.SetInt(i)
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		var s string
		if n, ok := x.(json.Number); ok {
			s = n.String()
		} else if v, ok := marker(m, "$int"); isMap && ok {
			s, _ = v.(string)
		} else {
			return out, errType
		}
		u, err := strconv.ParseUint(s, 10, 64)
		if err != nil || out.OverflowUint(u) {
			return out, errType
		}
		out.SetUint(u)
	case reflect.Float32, reflect.Float64:
		if n, ok := x.(json.Number); ok {
			f, err := strconv.ParseFloat(n.String(), 64)
			if err != nil {
				return out, errType
			}
			out.SetFloat(f)
		} else if !isMap {
			return out, errType
		} else if _, ok := marker(m, "$nan"); ok {
			out.SetFloat(math.NaN())
		} else if _, ok := marker(m, "$negzero"); ok {
			out.SetFloat(math.Copysign(0, -1))
		} else if v, ok := marker(m, "$inf"); ok {
			sign := 1
			if n, ok := v.(json.Number); ok && strings.HasPrefix(n.String(), "-") {
				sign = -1
			}
			out.SetFloat(math.Inf(sign))
		} else {
			return out, errType
		}
	case reflect.String:
		s, ok := x.(string)
		if !ok {
			return out, errType
		}
		out.SetString(s)
	case reflect.Slice:
		if t.Elem().Kind() == reflect.Uint8 && isMap {
			v, ok := marker(m, "$bytes")
			s, _ := v.(string)
			b, err := base64.StdEncoding.DecodeString(s)
			if !ok || err != nil {
				return out, errType
			}
			out.SetBytes(b)
			return out, nil
		}
		items, ok := x.([]any)
		if !ok && isMap {
			if v, ok2 := marker(m, "$tuple"); ok2 {
				items, ok = v.([]any)
			}
		}
		if !ok {
			if x == nil {
				return out, nil
			}
			return out, errType
		}
		s := reflect.MakeSlice(t, len(items), len(items))
		for i, it := range items {
			e, err := Dec(it, t.Elem())
			if err != nil {
				return out, err
			}
			s.Index(i).Set(e)
		}
		out.Set(s)
	case reflect.Map:
		if t.Key().Kind() != reflect.String || !isMap {
			return out, errType
		}
		mv := reflect.MakeMapWithSize(t, len(m))
		for k, it := range m {
			e, err := Dec(it, t.Elem())
			if err != nil {
				return out, err
			}
			mv.SetMapIndex(reflect.ValueOf(k).Convert(t.Key()), e)
		}
		out.Set(mv)
	case reflect.Struct:
		// Exported fields by name, all of them, nothing else.
		if !isMap {
			return out, errType
		}
		n := 0
		for i := 0; i < t.NumField(); i++ {
			f := t.Field(i)
			if !f.IsExported() {
				continue
			}
			n++
			it, ok := m[f.Name]
			if !ok {
				return out, errType
			}
			e, err := Dec(it, f.Type)
			if err != nil {
				return out, err
			}
			out.Field(i).Set(e)
		}
		if n != len(m) {
			return out, errType
		}
	default:
		return out, errType
	}
	return out, nil
}

// Parse decodes codec JSON keeping numbers exact.
func Parse(data []byte) (any, error) {
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	var x any
	err := d.Decode(&x)
	return x, err
}

var errorType = reflect.TypeOf((*error)(nil)).Elem()

func outcome(f reflect.Value, args []json.RawMessage) (res string) {
	t := f.Type()
	if len(args) != t.NumIn() {
		return fmt.Sprintf(`{"err":{"type":"TypeError","message":"expected %d arguments, got %d"}}`, t.NumIn(), len(args))
	}
	in := make([]reflect.Value, len(args))
	for i, raw := range args {
		x, err := Parse(raw)
		if err == nil {
			in[i], err = Dec(x, t.In(i))
		}
		if err != nil {
			return fmt.Sprintf(`{"err":{"type":"TypeError","message":"argument %d: expected %s"}}`, i+1, t.In(i))
		}
	}
	defer func() {
		if r := recover(); r != nil {
			msg, _ := json.Marshal(fmt.Sprint(r))
			res = `{"err":{"type":"panic","message":` + string(msg) + `}}`
		}
	}()
	out := f.Call(in)
	if n := len(out); n > 0 && t.Out(n-1) == errorType {
		if e := out[n-1]; !e.IsNil() {
			msg, _ := json.Marshal(e.Interface().(error).Error())
			return `{"err":{"type":"error","message":` + string(msg) + `}}`
		}
		out = out[:n-1]
	}
	switch len(out) {
	case 0:
		return `{"ok":null}`
	case 1:
		return `{"ok":` + Enc(out[0]) + `}`
	}
	parts := make([]string, len(out))
	for i, o := range out {
		parts[i] = Enc(o)
	}
	return `{"ok":{"$tuple":[` + strings.Join(parts, ",") + `]}}`
}

// Serve answers JSONL requests on stdin with one outcome line each.
func Serve(fns map[string]any) {
	r := bufio.NewReaderSize(os.Stdin, 1<<20)
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	for {
		line, err := r.ReadBytes('\n')
		if len(bytes.TrimSpace(line)) > 0 {
			var req struct {
				Fn   string            `json:"fn"`
				Args []json.RawMessage `json:"args"`
			}
			if json.Unmarshal(line, &req) != nil {
				fmt.Fprintln(w, `{"err":{"type":"ZartProtocolError","message":"bad request"}}`)
			} else if f, ok := fns[req.Fn]; !ok {
				fmt.Fprintf(w, `{"err":{"type":"ZartUnknownFunction","message":%q}}`+"\n", req.Fn)
			} else {
				fmt.Fprintln(w, outcome(reflect.ValueOf(f), req.Args))
			}
		}
		if err == io.EOF {
			return
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
	}
}
