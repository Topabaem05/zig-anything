// Package gokit is a small Go package used as an "original" in zig-anything tests.
package gokit

import (
	"errors"
	"strings"
)

// Mean returns the average of xs.
func Mean(xs []float64) (float64, error) {
	if len(xs) == 0 {
		return 0, errors.New("mean of empty input")
	}
	s := 0.0
	for _, x := range xs {
		s += x
	}
	return s / float64(len(xs)), nil
}

// Clamp limits x to [lo, hi]. It panics when lo > hi.
func Clamp(x, lo, hi int) int {
	if lo > hi {
		panic("clamp: lo > hi")
	}
	if x < lo {
		return lo
	}
	if x > hi {
		return hi
	}
	return x
}

// DivMod returns the truncated quotient and remainder (panics on b == 0).
func DivMod(a, b int) (int, int) {
	return a / b, a % b
}

// Words splits s around Unicode white space.
func Words(s string) []string {
	return strings.Fields(s)
}

// Reverse reverses the code points of s.
func Reverse(s string) string {
	r := []rune(s)
	for i, j := 0, len(r)-1; i < j; i, j = i+1, j-1 {
		r[i], r[j] = r[j], r[i]
	}
	return string(r)
}
