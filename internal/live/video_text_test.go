package live

import (
	"context"
	"errors"
	"image"
	"testing"

	"example.com/codex-vision/internal/platform"
)

var playerCrop = platform.Rect{X: -300, Y: 40, Width: 240, Height: 135}

func (s *testStream) VideoFrame(ctx context.Context, display int, crop platform.Rect) (*image.RGBA, error) {
	if display != 1 || crop != (platform.Rect{X: 20, Y: 40, Width: 240, Height: 135}) {
		return nil, errors.New("wrong crop or display")
	}
	s.copies.Add(1)
	return image.NewRGBA(image.Rect(0, 0, crop.Width, crop.Height)), ctx.Err()
}

func (f *streamDesk) ReadVideoText(ctx context.Context, im *image.RGBA) ([]platform.VideoTextLine, error) {
	if im.Bounds() != image.Rect(0, 0, 240, 135) {
		return nil, errors.New("overshared with OCR")
	}
	b := platform.Rect{X: 30, Y: 20, Width: 80, Height: 24}
	return []platform.VideoTextLine{
		{Bounds: b, Text: "  Turn   on captions  "},
		{Bounds: b, Text: "1:23"},
		{Bounds: b, Text: "подпись"},
		{Bounds: b, Text: "a\tb"},
		{Bounds: platform.Rect{X: 234, Width: 10, Height: 15}, Text: "Outside"},
	}, ctx.Err()
}

func TestVideoTextBoundaries(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	if d.allowed["video_text"] || d.scopedCall(ctx, "video_text", raw(object{}), "rapid", "desktop", nil).Success {
		t.Fatal("model could request local OCR")
	}
	st, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	for _, invalid := range []platform.Rect{
		{}, {X: -40, Width: 300, Height: 100}, {Width: 10, Height: 10}, {X: 10, Width: 640, Height: 480},
	} {
		if _, _, err := st.VideoText(ctx, invalid, 0); err == nil {
			t.Fatal("bad crop", invalid)
		}
	}
	lines, revision, err := st.VideoText(ctx, playerCrop, 0)
	if err != nil || revision != 1 || len(lines) != 1 || lines[0].Text != "Turn on captions" ||
		lines[0].Bounds.X != -270 || lines[0].Bounds.Y != 60 {
		t.Fatal("wrong video lines", lines, revision, err)
	}
	same, rev, err := st.VideoText(ctx, playerCrop, revision)
	if err != nil || same != nil || rev != revision || f.source.copies.Load() != 1 {
		t.Fatal("static video was rescanned")
	}
	f.changedLayout.Store(true)
	if _, _, err := st.VideoText(ctx, playerCrop, 0); err == nil {
		t.Fatal("stale display layout")
	}
	f.changedLayout.Store(false)
	st.Close()
	if _, _, err := st.VideoText(ctx, playerCrop, 0); err == nil || f.source.copies.Load() != 1 {
		t.Fatal("OCR continued after closing LIVE")
	}
}

func TestLocalVideoTextSession(t *testing.T) {
	d, f := streamDesktop(t)
	ctx, cancel := context.WithCancel(t.Context())
	commands, out, ui, exit := make(chan command, 4), make(chan object, 4), make(chan object, 8), make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	defer func() { cancel(); next(t, exit) }()
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	scan := command{Type: "video_text", Scope: "desktop", Region: playerCrop, ScanID: 2, Live: true}
	commands <- scan
	if next(t, ui)["revision"] != uint64(0) || f.opens.Load() != 0 {
		t.Fatal("OCR started LIVE")
	}
	commands <- command{Type: "live_start", Scope: "desktop"}
	if next(t, ui)["type"] != "live_ready" {
		t.Fatal("no LIVE")
	}
	commands <- scan
	result := next(t, ui)
	if result["type"] != "video_text" || result["scan_id"] != scan.ScanID || result["revision"] != uint64(1) ||
		len(result["labels"].([]platform.VideoTextLine)) != 1 || len(out) != 0 || len(f.Actions) != 0 {
		t.Fatal("unexpected OCR forwarding", result)
	}
	commands <- command{Type: "live_stop"}
	if next(t, ui)["type"] != "live_stopped" {
		t.Fatal("no LIVE stop")
	}
	commands <- scan
	if next(t, ui)["revision"] != uint64(0) || f.source.copies.Load() != 1 {
		t.Fatal("OCR after LIVE")
	}
}

func TestCancelledVideoReadDropsResult(t *testing.T) {
	d, _ := streamDesktop(t)
	ctx := t.Context()
	st, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	reader := newVideoReader()
	scan := command{Type: "video_text", Scope: "desktop", Region: playerCrop, ScanID: 7, Live: true}
	reject := func(v object) { t.Fatalf("cancelled scan emitted %+v", v) }
	reader.handle(ctx, st, scan, reject)
	reader.handle(ctx, st, command{Type: "video_text_off"}, reject)
	reader.complete(ctx, st, next(t, reader.done), reject)
	if reader.busy {
		t.Fatal("worker never released")
	}
}
