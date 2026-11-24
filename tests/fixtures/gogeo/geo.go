package geo

import (
	"errors"
	"math"
)

// Point is a position on a plane.
type Point struct {
	X, Y float64
}

// Box has a name and two corners.
type Box struct {
	Name     string `json:"name"`
	Min, Max Point
}

func Dist(a, b Point) float64 {
	return math.Hypot(b.X-a.X, b.Y-a.Y)
}

func Mid(a, b Point) Point {
	return Point{X: (a.X + b.X) / 2, Y: (a.Y + b.Y) / 2}
}

func Area(b Box) (float64, error) {
	w, h := b.Max.X-b.Min.X, b.Max.Y-b.Min.Y
	if w < 0 || h < 0 {
		return 0, errors.New("inverted box " + b.Name)
	}
	return w * h, nil
}
