package observation

import (
	"bytes"
	"context"
	"example.com/codex-vision/internal/platform"
	"image"
	"image/color"
	"sync/atomic"
	"testing"
	"time"
)

func TestVerificationDelay(t *testing.T) {
	for elapsed, want := range map[time.Duration]time.Duration{0: 50, 9: 41, 40: 10, 87: 10} {
		if got := verificationDelay(elapsed * time.Millisecond); got != want*time.Millisecond {
			t.Errorf("after %d ms got %v, want %d ms", elapsed, got, want)
		}
	}
}

func TestFocusFiltersClockButKeepsFullPreview(t *testing.T) {
	var clock atomic.Uint32
	source := func(ctx context.Context) (Sample, error) {
		im := image.NewRGBA(image.Rect(0, 0, 320, 180))
		for y := 0; y < 180; y++ {
			for x := 200; x < 320; x++ {
				im.SetRGBA(x, y, color.RGBA{uint8(clock.Load()), 0, 0, 255})
			}
		}
		return Sample{Image: im, Bounds: platform.Rect{Width: 320, Height: 180}}, ctx.Err()
	}
	m := New(source, nil)
	defer m.Close()
	o := options()
	o.WatchRegion = &platform.Rect{Width: 160, Height: 160}
	s, f, e := m.Start(context.Background(), o)
	if e != nil || f.Width != 160 {
		t.Fatal(s, f, e)
	}
	clock.Store(120)
	eventually(t, func() bool { return m.Status().LocalFrames >= 3 })
	s, f, e = m.Next(context.Background(), s.ID, s.Sequence, 0)
	if e != nil || f != nil || s.Sequence != 1 {
		t.Fatal("clock leaked into model delivery", s, e)
	}
	m.mu.Lock()
	width := m.preview.Width
	m.mu.Unlock()
	if width != 320 {
		t.Fatal("preview cropped", width)
	}
	id := s.ID
	_, e = m.Focus(id, platform.Rect{X: 200, Width: 100, Height: 160}, nil, nil)
	if e != nil {
		t.Fatal(e)
	}
	s, f, e = m.Next(context.Background(), id, 1, time.Second)
	if e != nil || f == nil || f.Bounds.X != 200 || s.ID != id {
		t.Fatal(s, f, e)
	}
}

func TestActionWaitOneCallbackAndOneScopedImage(t *testing.T) {
	for _, timeout := range []bool{false, true} {
		t.Run(map[bool]string{false: "response", true: "timeout"}[timeout], func(t *testing.T) {
			var value atomic.Uint32
			var cursor atomic.Int32
			m := New(source(&value, &cursor), nil)
			defer m.Close()
			o := options()
			o.WatchRegion = &platform.Rect{X: 50, Y: 40, Width: 180, Height: 100}
			s, _, e := m.Start(context.Background(), o)
			if e != nil {
				t.Fatal(e)
			}
			calls := 0
			wait := 2500 * time.Millisecond
			if timeout {
				wait = 600 * time.Millisecond
			}
			result, status, frame, e := m.ActAndWait(context.Background(), s.ID, ActionWaitOptions{Settle: 100 * time.Millisecond, Wait: wait}, func(context.Context) error {
				calls++
				if !timeout {
					value.Store(80)
					go func() { time.Sleep(850 * time.Millisecond); value.Store(170) }()
				}
				return nil
			})
			if e != nil || calls != 1 || !result.Posted || result.RetryAction || result.ResponseVerified || frame == nil || frame.Bounds.Width != 180 || status.ImagesReturned != 2 {
				t.Fatal(result, status, frame, e, calls)
			}
			if result.TimedOut != timeout || (!timeout && !result.SubsequentChangeObserved) {
				t.Fatal(result)
			}
		})
	}
}
func TestActionWaitStopsWithoutRetry(t *testing.T) {
	var value atomic.Uint32
	var cursor atomic.Int32
	m := New(source(&value, &cursor), nil)
	defer m.Close()
	o := options()
	o.WatchRegion = &platform.Rect{Width: 160, Height: 160}
	s, _, e := m.Start(context.Background(), o)
	if e != nil {
		t.Fatal(e)
	}
	calls := 0
	r, _, f, e := m.ActAndWait(context.Background(), s.ID, ActionWaitOptions{Settle: 100 * time.Millisecond, Wait: time.Second}, func(context.Context) error { calls++; m.Stop(); return nil })
	if e == nil || calls != 1 || !r.Posted || f != nil || r.RetryAction {
		t.Fatal(r, f, e, calls)
	}
}

func TestActionWaitMarkerAndAttentionCancellation(t *testing.T) {
	for _, changeFocus := range []bool{false, true} {
		t.Run(map[bool]string{false: "marker", true: "focus_changed"}[changeFocus], func(t *testing.T) {
			var phase atomic.Uint32
			capture := func(ctx context.Context) (Sample, error) {
				im := image.NewRGBA(image.Rect(0, 0, 320, 180))
				v := phase.Load()
				for y := 0; y < 160; y++ {
					for x := 0; x < 160; x++ {
						im.SetRGBA(x, y, color.RGBA{uint8(v * 80), 0, 0, 255})
					}
				}
				for y := 10; y < 30; y++ {
					for x := 200; x < 220; x++ {
						red := uint8(0)
						if v == 1 {
							red = 255
						}
						im.SetRGBA(x, y, color.RGBA{red, 0, 0, 255})
					}
				}
				return Sample{Image: im, Bounds: platform.Rect{Width: 320, Height: 180}}, ctx.Err()
			}
			m := New(capture, nil)
			defer m.Close()
			o := options()
			o.WatchRegion = &platform.Rect{Width: 160, Height: 160}
			o.ReadyRegion = &platform.Rect{X: 200, Y: 10, Width: 20, Height: 20}
			s, _, e := m.Start(context.Background(), o)
			if e != nil {
				t.Fatal(e)
			}
			calls := 0
			r, _, f, e := m.ActAndWait(context.Background(), s.ID, ActionWaitOptions{Settle: 100 * time.Millisecond, Wait: 2500 * time.Millisecond}, func(context.Context) error {
				calls++
				phase.Store(1)
				if changeFocus {
					_, err := m.Focus(s.ID, platform.Rect{Width: 150, Height: 150}, nil, nil)
					return err
				}
				go func() { time.Sleep(850 * time.Millisecond); phase.Store(2) }()
				return nil
			})
			if calls != 1 || r.RetryAction {
				t.Fatal(r, calls)
			}
			if changeFocus {
				if e == nil || f != nil {
					t.Fatal("scope change did not abort", r, e)
				}
			} else if e != nil || f == nil || !r.MarkerDepartureObserved || !r.SubsequentChangeObserved || r.TimedOut {
				t.Fatal(r, e)
			}
		})
	}
}
func TestCancelledActionWaitDoesNotInvokeInput(t *testing.T) {
	var value atomic.Uint32
	var cursor atomic.Int32
	m := New(source(&value, &cursor), nil)
	defer m.Close()
	o := options()
	o.WatchRegion = &platform.Rect{Width: 160, Height: 160}
	s, _, e := m.Start(context.Background(), o)
	if e != nil {
		t.Fatal(e)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	calls := 0
	r, _, f, e := m.ActAndWait(ctx, s.ID, ActionWaitOptions{Settle: 100 * time.Millisecond, Wait: time.Second}, func(context.Context) error { calls++; return nil })
	if e == nil || calls != 0 || f != nil || r.Attempted {
		t.Fatal(r, e, calls)
	}
}

func TestRapidWaitEncodesOnlyDeliveredSamples(t *testing.T) {
	for _, send := range []bool{false, true} {
		var value atomic.Uint32
		var cursor atomic.Int32
		m := New(source(&value, &cursor), nil)
		o := options()
		o.Mode = "task"
		o.WatchRegion = &platform.Rect{X: 40, Y: 20, Width: 120, Height: 100}
		start, _, err := m.Start(t.Context(), o)
		if err != nil {
			t.Fatal(err)
		}
		result, st, f, err := m.ActAndWait(t.Context(), start.ID, ActionWaitOptions{
			Interactive: true, SingleChange: true, Settle: 100 * time.Millisecond, Wait: 400 * time.Millisecond, SuppressTimeoutImage: !send,
		}, func(context.Context) error { cursor.Store(80); return nil })
		if err != nil || !result.TimedOut || result.OwnChangeObserved || result.RetryAction || st.LocalFrames <= st.EncodedFrames {
			t.Fatal(result, st, err)
		}
		if send {
			if f == nil || f.Bounds != *o.WatchRegion || len(f.Data) == 0 || f.Cursor == nil || f.Cursor.X != 80 || st.EncodedFrames != 2 {
				t.Fatal("missing or stale final sample", st)
			}
		} else if f != nil || st.EncodedFrames != 1 {
			t.Fatal("intermediate frames were encoded", st)
		}
		m.mu.Lock()
		retained := m.actionSource != nil || m.actionSequence != 0 || m.interactiveWaiters != 0
		m.mu.Unlock()
		m.Close()
		if retained {
			t.Fatal("retained raw frame after action")
		}
	}
}

func TestNativeFingerprintMatchesGeneric(t *testing.T) {
	im := image.NewRGBA(image.Rect(-80, -75, 690, 440))
	sub := im.SubImage(image.Rect(-35, -60, 555, 395)).(*image.RGBA)
	for y := sub.Rect.Min.Y; y < sub.Rect.Max.Y; y++ {
		for x := sub.Rect.Min.X; x < sub.Rect.Max.X; x++ {
			sub.SetRGBA(x, y, color.RGBA{byte(x), byte(y), byte(x * y), byte(x - y)})
		}
	}
	mask := image.Rect(10, 30, 120, 125)
	a, b := signature(sub, mask), signature(struct{ image.Image }{sub}, mask)
	if a.active != b.active || a.width != b.width || a.height != b.height || !bytes.Equal(a.rgb, b.rgb) {
		t.Fatal("grid or mask changed")
	}
}

func TestConcurrentPublicationMatchesOnlyIdenticalActionFrame(t *testing.T) {
	for _, tc := range []string{"same", "pixel", "intervening", "same-previews", "changed-preview", "changed-back"} {
		t.Run(tc, func(t *testing.T) {
			var value atomic.Uint32
			var cursor atomic.Int32
			get := source(&value, &cursor)
			m := New(get, nil)
			defer m.Close()
			o := options()
			o.Interval = 10 * time.Second
			st, _, err := m.Start(t.Context(), o)
			if err != nil {
				t.Fatal(err)
			}
			selected, _ := get(t.Context())
			published, _ := get(t.Context())
			if tc == "pixel" {
				// A one-unit difference can be invisible in JPEG and the coarse grid.
				published.Image.(*image.RGBA).SetRGBA(245, 144, color.RGBA{1, 0, 0, 255})
			}
			m.mu.Lock()
			s := sampledState{frame: m.preview, source: selected.Image, sig: m.sampleSig, epoch: m.focusEpoch, generation: m.generation}
			next := *m.preview
			next.Sequence++
			if tc == "intervening" {
				next.Sequence++
			}
			m.latest = &next
			m.setPreviewLocked(&next, published.Image)
			m.status.Sequence = next.Sequence
			// While the detail crop is encoding, the sampler may replace the
			// preview without publishing another significant sequence.
			if tc == "same-previews" || tc == "changed-preview" || tc == "changed-back" {
				for i := 0; i < 2; i++ {
					preview := next
					preview.Data = nil
					raw, _ := get(t.Context())
					if (tc == "changed-preview" && i == 1) || (tc == "changed-back" && i == 0) {
						raw.Image.(*image.RGBA).SetRGBA(245, 144, color.RGBA{1, 0, 0, 255})
					}
					m.setPreviewLocked(&preview, raw.Image)
				}
			}
			m.mu.Unlock()
			_, frame, err := m.deliverSample(t.Context(), st.ID, s)
			if err != nil || (frame.Sequence == next.Sequence) != (tc == "same" || tc == "same-previews") {
				t.Fatal("wrong publication acknowledged", tc, err)
			}
		})
	}
}
