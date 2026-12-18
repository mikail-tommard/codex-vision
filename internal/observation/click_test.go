package observation

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/draw"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

func TestClickReferenceUsesDeliveredNativeArea(t *testing.T) {
	b := platform.Rect{X: -600, Y: 40, Width: 422, Height: 277}
	area := platform.Rect{X: -530, Y: 62, Width: 311, Height: 187}
	origin := image.Pt(50, 23)
	src := image.NewRGBA(image.Rect(0, 0, b.Width, b.Height).Add(origin))
	f := Frame{Bounds: area}
	plain, _ := json.Marshal(f)
	f.bindClickReference(src, b)
	withRef, _ := json.Marshal(f)
	if f.ClickReference == nil || !bytes.Equal(plain, withRef) {
		t.Fatal("click reference missing or exposed over the wire")
	}
	pt := image.Pt(area.X+area.Width-1, area.Y+area.Height-1)
	ref := f.ClickReference
	src.SetRGBA(origin.X+100, origin.Y+34, color.RGBA{R: 8})
	if !ref.matches(src, b, pt.X, pt.Y) {
		t.Fatal("unrelated pixels invalidated a matching target")
	}
	// A single native pixel at the very end of a partial tile must count.
	src.SetRGBA(origin.X+pt.X-b.X, origin.Y+pt.Y-b.Y, color.RGBA{G: 1})
	if ref.matches(src, b, pt.X, pt.Y) {
		t.Fatal("accepted a changed pixel at a cropped edge")
	}
	src.SetRGBA(origin.X+pt.X-b.X, origin.Y+pt.Y-b.Y, color.RGBA{})
	if ref.matches(src, b, pt.X+1, pt.Y) {
		t.Fatal("accepted unseen point outside a detail frame")
	}
	moved := b
	moved.X++
	if ref.matches(src, moved, pt.X, pt.Y) {
		t.Fatal("accepted a moved capture")
	}
	if ref.matches(nil, b, pt.X, pt.Y) {
		t.Fatal("missing pixels are not proof")
	}
}

func TestClickReferenceRechecksLatestSampleDuringPreflight(t *testing.T) {
	b := platform.Rect{Width: 320, Height: 180}
	var phase atomic.Int32
	m := New(func(ctx context.Context) (Sample, error) {
		im := image.NewRGBA(image.Rect(0, 0, b.Width, b.Height))
		n := phase.Load()
		if n > 0 {
			draw.Draw(im, image.Rect(0, 0, 320, 70), image.White, image.Point{}, draw.Src)
		}
		if n == 2 {
			im.Set(160, 140, image.White)
		}
		return Sample{Image: im, Bounds: b}, ctx.Err()
	}, nil)
	defer m.Close()
	o := options()
	o.Mode, o.LocalClicks, o.WatchRegion, o.Stability = "task", true, &b, 5*time.Second
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	st, f, err := m.Start(ctx, o)
	if err != nil {
		t.Fatal(err)
	}
	check := func() (bool, error) { return m.ClickMatches(st.ID, st.FocusVersion, f.ClickReference, 160, 140) }
	stop := errors.New("stop before input")
	opt := ActionWaitOptions{Interactive: true, FreshClick: true, Wait: time.Second, Settle: 100 * time.Millisecond}
	_, _, _, err = m.ActAndWait(ctx, st.ID, opt, func(ctx context.Context) error {
		// Model two new captures arriving during a slow foreground check.
		// Neither has been published by the general stability filter.
		for _, n := range []int32{1, 2} {
			phase.Store(n)
			since := time.Now()
			for {
				s, err := m.sample(ctx, st.ID, st.FocusVersion, m.Status().PreviewSequence)
				if err != nil {
					return err
				}
				if !s.frame.CapturedAt.Before(since) {
					break
				}
			}
			if ok, err := check(); err != nil || ok != (n == 1) || m.Status().Sequence != st.Sequence {
				t.Fatal("wrong decision for a newer raw sample", n, ok, err)
			}
		}
		return stop
	})
	if err != stop {
		t.Fatal("unexpected preflight outcome", err)
	}
	if ok, err := check(); ok || err == nil {
		t.Fatal("retained click eligibility after the action ended")
	}
}

func BenchmarkPanelClick(b *testing.B) {
	bounds := platform.Rect{Width: 1920, Height: 1080}
	im := image.NewRGBA(image.Rect(0, 0, bounds.Width, bounds.Height))
	frame := &Frame{Bounds: bounds}
	frame.bindClickReference(im, bounds)
	b.Run("reference", func(b *testing.B) {
		for b.Loop() {
			frame.bindClickReference(im, bounds)
		}
	})
	b.Run("check", func(b *testing.B) {
		for b.Loop() {
			if !frame.ClickReference.matches(im, bounds, 900, 640) {
				b.Fatal("reference mismatch")
			}
		}
	})
}
