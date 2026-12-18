package observation

import (
	"image"
	"time"

	"example.com/codex-vision/internal/platform"
)

// Keep only a small native-resolution fingerprint from the existing sampler.
// The general change detector still decides whether an action has settled.
type editWatch struct {
	bounds, region platform.Rect
	baseline       fingerprint
	stable         persistence
}

func watchEdit(before sampledState, point platform.Point) editWatch {
	b := before.frame.Bounds
	if !b.Contains(point.X, point.Y) {
		return editWatch{}
	}
	x, y := max(b.X, point.X-22), max(b.Y, point.Y-24)
	region := platform.Rect{X: x, Y: y, Width: min(point.X+22, b.X+b.Width) - x, Height: min(point.Y+24, b.Y+b.Height) - y}
	w := editWatch{bounds: b, region: region}
	w.baseline = w.fingerprint(before)
	return w
}

func (w *editWatch) fingerprint(s sampledState) fingerprint {
	if s.source == nil || s.frame.Bounds != w.bounds || s.source.Bounds().Dx() != w.bounds.Width || s.source.Bounds().Dy() != w.bounds.Height {
		return fingerprint{}
	}
	return signature(view(s.source, w.bounds, w.region))
}

func (w *editWatch) changed(s sampledState, settle time.Duration) bool {
	if w.baseline.active == 0 {
		return false
	}
	now := w.fingerprint(s)
	if now.active != w.baseline.active {
		w.stable = persistence{}
		return false
	}
	accepted, fraction, _ := w.stable.filter(w.baseline, now, s.frame.CapturedAt, settle)
	if fraction < 12.0/float64(now.active) {
		return false
	}
	// changedRect adds one cell on each side. Reject a thin blinking
	// insertion caret or underline, even when it lasts for a full settle.
	d := changedRect(w.baseline, accepted, image.Rect(0, 0, now.width, now.height))
	return d.Dx() >= 6 && d.Dy() >= 7
}
