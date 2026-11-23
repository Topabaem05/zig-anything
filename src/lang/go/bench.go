// zig-anything bench loop (package za). Generated; do not edit.
package za

import (
	"bufio"
	"encoding/json"
	"os"
	"reflect"
	"runtime"
	"sort"
	"strconv"
	"time"
)

// Stats reads the port's native counters (calls, allocs, bytes, live,
// peak); Reset starts a new measurement (za_stats, za_stats_reset).
type Stats struct {
	Read  func() [5]uint64
	Reset func()
}

func decodeArgs(t reflect.Type, raws []json.RawMessage) ([]reflect.Value, bool) {
	if len(raws) != t.NumIn() {
		return nil, false
	}
	in := make([]reflect.Value, len(raws))
	for i, raw := range raws {
		x, err := Parse(raw)
		if err != nil {
			return nil, false
		}
		if in[i], err = Dec(x, t.In(i)); err != nil {
			return nil, false
		}
	}
	return in, true
}

func callQuiet(f reflect.Value, in []reflect.Value) {
	defer func() { _ = recover() }()
	f.Call(in)
}

func pass(f reflect.Value, calls [][]reflect.Value) {
	for _, in := range calls {
		callQuiet(f, in)
	}
}

// Bench times the original and the port on the recorded cases (flaky ones
// skipped) and writes one zig-anything/bench@1 line to stdout.
func Bench(orig, port map[string]any, casesPath string, minMs int, st Stats) error {
	f, err := os.Open(casesPath)
	if err != nil {
		return err
	}
	defer f.Close()
	byFn := map[string][][]json.RawMessage{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<30)
	for sc.Scan() {
		var c struct {
			Fn    string            `json:"fn"`
			Args  []json.RawMessage `json:"args"`
			Flaky bool              `json:"flaky"`
		}
		if json.Unmarshal(sc.Bytes(), &c) != nil || c.Flaky {
			continue
		}
		byFn[c.Fn] = append(byFn[c.Fn], c.Args)
	}
	if err := sc.Err(); err != nil {
		return err
	}
	names := make([]string, 0, len(byFn))
	for n := range byFn {
		if orig[n] != nil && port[n] != nil {
			names = append(names, n)
		}
	}
	sort.Strings(names)
	rows := []map[string]any{}
	for _, name := range names {
		row := map[string]any{"fn": name, "calls": len(byFn[name])}
		for _, side := range []string{"original", "port"} {
			fn := reflect.ValueOf(orig[name])
			if side == "port" {
				fn = reflect.ValueOf(port[name])
			}
			var calls [][]reflect.Value
			for _, raws := range byFn[name] {
				if in, ok := decodeArgs(fn.Type(), raws); ok {
					calls = append(calls, in)
				}
			}
			n := len(calls)
			if n == 0 {
				n = 1
			}
			rounds, start := 0, time.Now()
			var elapsed time.Duration
			for {
				pass(fn, calls)
				rounds++
				elapsed = time.Since(start)
				if elapsed >= time.Duration(minMs)*time.Millisecond {
					break
				}
			}
			row[side+"_ns"] = elapsed.Nanoseconds() / int64(rounds*n)
			// Go heap allocations per call (runtime.MemStats.Mallocs).
			var m0, m1 runtime.MemStats
			runtime.ReadMemStats(&m0)
			pass(fn, calls)
			runtime.ReadMemStats(&m1)
			row[side+"_host_objects"] = round3(float64(m1.Mallocs-m0.Mallocs) / float64(n))
			if side == "port" && st.Read != nil {
				st.Reset()
				base := st.Read()[3]
				pass(fn, calls)
				s := st.Read()
				row["port_native_allocs"] = round3(float64(s[1]) / float64(n))
				peak := uint64(0)
				if s[4] > base {
					peak = s[4] - base
				}
				row["port_native_peak"] = peak
			}
		}
		rows = append(rows, row)
	}
	out, err := json.Marshal(map[string]any{"schema": "zig-anything/bench@1", "functions": rows})
	if err != nil {
		return err
	}
	_, err = os.Stdout.Write(append(out, '\n'))
	return err
}

func round3(x float64) float64 {
	v, _ := strconv.ParseFloat(strconv.FormatFloat(x, 'f', 3, 64), 64)
	return v
}
