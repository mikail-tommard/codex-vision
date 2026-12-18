package observation

import (
	"image"
	"image/draw"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

func TestEditWatchRequiresPersistentLocalPixels(t *testing.T) {
	b := platform.Rect{X: -600, Y: 40, Width: 300, Height: 190}
	makeSample := func(ms int, edit image.Rectangle) sampledState {
		origin := image.Pt(50, 23)
		pixels := image.NewRGBA(image.Rect(0, 0, b.Width, b.Height).Add(origin))
		draw.Draw(pixels, edit.Add(origin), image.White, image.Point{}, draw.Src)
		frame := &Frame{Bounds: b, CapturedAt: time.UnixMilli(int64(ms))}
		return sampledState{frame: frame, source: pixels}
	}
	const hold = 100 * time.Millisecond
	empty := image.Rectangle{}
	glyph := image.Rect(80, 90, 88, 102)
	for _, tc := range []struct {
		name          string
		first, second image.Rectangle
		want          bool
	}{
		{"letter", glyph, glyph, true},
		{"caret", image.Rect(80, 90, 82, 110), image.Rect(80, 90, 82, 110), false},
		{"underline", image.Rect(72, 90, 90, 92), image.Rect(72, 90, 90, 92), false},
		{"flash", glyph, empty, false},
		{"delayed", empty, glyph, false},
		{"nearby", glyph.Add(image.Pt(68, 0)), glyph.Add(image.Pt(68, 0)), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := watchEdit(makeSample(0, empty), platform.Point{X: b.X + 80, Y: b.Y + 90})
			if w.changed(makeSample(10, tc.first), hold) || w.changed(makeSample(109, tc.first), hold) ||
				w.changed(makeSample(110, tc.second), hold) != tc.want {
				t.Fatal("incorrect local change or settle")
			}
		})
	}
}
