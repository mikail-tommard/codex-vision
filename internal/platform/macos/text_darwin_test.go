//go:build darwin && cgo

package macos

import (
	"context"
	"image"
	"image/draw"
	"image/png"
	"os"
	"strings"
	"testing"
	"time"
)

func TestTextSearchBounds(t *testing.T) {
	im := image.NewRGBA(image.Rect(0, 0, 10, 10))
	if _, err := findText(t.Context(), im, ""); err == nil {
		t.Fatal("empty phrase")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := findText(ctx, im, "Export"); err == nil {
		t.Fatal("cancelled")
	}
	if _, err := (&Desktop{}).ReadVideoText(ctx, im); err == nil {
		t.Fatal("cancelled video text read")
	}
}

func TestTextSearchFixture(t *testing.T) {
	path := os.Getenv("CODEX_VISION_TEXT_FIXTURE")
	if path == "" {
		t.Skip("requires text.png from scripts/test-live.sh")
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	im, err := png.Decode(f)
	if err != nil {
		t.Fatal(err)
	}
	rgba := image.NewRGBA(im.Bounds())
	draw.Draw(rgba, im.Bounds(), im, im.Bounds().Min, draw.Src)
	started := time.Now()
	lines, err := (&Desktop{}).ReadVideoText(t.Context(), rgba)
	found := false
	for _, line := range lines {
		if strings.Contains(strings.ToLower(line.Text), "export") && line.Bounds.Contains(86*im.Bounds().Dx()/580, 47*im.Bounds().Dy()/240) {
			found = true
		}
	}
	t.Logf("video text in %s", time.Since(started))
	if err != nil || !found {
		t.Error("English video label or coordinates missing", lines, err)
	}
	for _, tc := range []struct {
		query string
		x, y  int
	}{
		{"export", 86, 47},
		{"печать", 320, 191},
		{"docs", 65, 125},
		{"here", 0, 0},
		{"config", 0, 0},
		{"Zoom", 0, 0},
		{"port", 0, 0},
		{"absent", 0, 0},
	} {
		started := time.Now()
		rect, err := findText(t.Context(), im, tc.query)
		t.Logf("%q %v in %s", tc.query, rect, time.Since(started))
		if tc.x == 0 {
			if err == nil {
				t.Error("missing or ambiguous phrase", tc.query)
			}
			continue
		}
		if err != nil || !rect.Contains(tc.x*im.Bounds().Dx()/580, tc.y*im.Bounds().Dy()/240) {
			t.Error("not found or wrong coordinates", tc.query, err)
		}
	}
}
