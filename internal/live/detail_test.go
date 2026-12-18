package live

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/draw"
	"image/jpeg"
	"strings"
	"testing"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

// A window on a display to the left of the primary display. A small edit
// near its lower right should map to the same desktop point after cropping.
type wideEditor struct{ cardEditor }

func (e *wideEditor) Monitors(ctx context.Context) ([]platform.Monitor, error) {
	return []platform.Monitor{
		{ID: "left", Bounds: platform.Rect{X: -2048, Width: 2048, Height: 1200}},
		{ID: "main", Bounds: platform.Rect{Width: 512, Height: 900}, Primary: true},
	}, ctx.Err()
}
func (e *wideEditor) Windows(ctx context.Context) ([]platform.Window, error) {
	w, err := e.Desktop.Windows(ctx)
	w[0].Bounds = platform.Rect{X: -2000, Y: 60, Width: 1920, Height: 1080}
	return w, err
}
func (e *wideEditor) Active(ctx context.Context) (platform.Window, error) {
	w, err := e.Windows(ctx)
	return w[0], err
}
func (e *wideEditor) Capture(ctx context.Context, r platform.Rect) (image.Image, error) {
	im := image.NewRGBA(image.Rect(0, 0, r.Width, r.Height))
	draw.Draw(im, im.Bounds(), image.White, image.Point{}, draw.Src)
	if n := e.count.Load(); n >= 1 {
		draw.Draw(im, image.Rect(1430, 690, 1550, 770), image.Black, image.Point{}, draw.Src)
		if n > 1 {
			draw.Draw(im, im.Bounds(), image.Black, image.Point{}, draw.Src)
		}
	}
	return im, ctx.Err()
}
func (e *wideEditor) OpenDisplayStream(ctx context.Context, screens []platform.Monitor) (platform.DisplayStream, error) {
	return &wideStream{}, ctx.Err()
}

type wideStream struct{ testStream }

func (s *wideStream) Revision(ctx context.Context) (uint64, error) { return 1, ctx.Err() }
func (s *wideStream) Latest(ctx context.Context) (image.Image, uint64, error) {
	return image.NewRGBA(image.Rect(0, 0, 2560, 1200)), 1, ctx.Err()
}
func decodedFrame(t *testing.T, data any) image.Image {
	t.Helper()
	_, b, ok := strings.Cut(data.(string), ",")
	if !ok {
		t.Fatal("missing image")
	}
	raw, err := base64.StdEncoding.DecodeString(b)
	if err != nil {
		t.Fatal(err)
	}
	im, err := jpeg.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	return im
}
func TestLiveDetailMapping(t *testing.T) {
	base, _ := testDesktop(t, true)
	e := &wideEditor{}
	cfg := base.svc.Config
	cfg.Allow = append(cfg.Allow, "keyboard_hotkey")
	d, err := Connect(t.Context(), cfg, e, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	ctx := t.Context()
	st, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	task := &turn{scope: "desktop", stream: st, prepareInput: true, speed: "rapid"}
	// Exercise full-resolution geometry independently of the 450 ms prefetch
	// budget. Race instrumentation can take longer to encode a 1920x1080 view.
	// TestRapidLiveStartsWithSeparateActionView covers automatic prefetch.
	id := d.svc.LiveInputWindow(ctx)
	if id == "" {
		t.Fatal("missing foreground window")
	}
	foreground := d.call(ctx, "desktop_observe", raw(object{"window_id": id}), task.speed).initialImage()
	r := d.screenWithForeground(ctx, task.scope, st, nil, foreground)
	first := r.initialImage()
	if len(first) != 4 || r.Snapshot.View.Width != 960 || r.Snapshot.View.Bounds.X != -2048 ||
		decodedFrame(t, first[1]["url"]).Bounds().Dx() != 960 || decodedFrame(t, first[3]["url"]).Bounds().Dx() != 1280 {
		t.Fatalf("expected a compact overview and a full foreground window, got %d items", len(first))
	}
	_, hint, _ := strings.Cut(first[2]["text"].(string), "view_id=")
	view, _, _ := strings.Cut(hint, " ")
	request := object{"view_id": view, "steps": duplicateCards(1)[0]["steps"], "wait_ms": 3500}
	r = d.call(ctx, "desktop_act", raw(request), "rapid")
	view = editorView(t, r)
	var result struct {
		Frame observation.Frame `json:"frame"`
	}
	if json.Unmarshal([]byte(r.Items[0]["text"].(string)), &result) != nil || result.Frame.Kind != "detail" {
		t.Fatalf("expected detail, got %v", r.Items[0]["text"])
	}
	b := result.Frame.Bounds
	im := decodedFrame(t, r.Items[1]["imageUrl"])
	x, y := -2000+1490-b.X, 60+720-b.Y
	red, _, _, _ := im.At(x, y).RGBA()
	if im.Bounds().Dx() != 720 || im.Bounds().Dy() != 448 || !image.Pt(x, y).In(im.Bounds()) || red > 10000 ||
		!result.Frame.FullBounds.Includes(b) || b.X <= -2000 || b.Y <= 60 || b.Width != 720 || b.Height != 448 {
		t.Fatalf("wrong crop %v %v %v", b, im.Bounds(), result.Frame.FullBounds)
	}
	t.Logf("overview 960x450, foreground 1280x720, result %vx%v, origin %v,%v", b.Width, b.Height, b.X, b.Y)
	request = object{"view_id": view, "steps": []object{{"action": "click", "x": x, "y": y}}, "wait_ms": 3500}
	if d.call(ctx, "desktop_act", raw(request), "rapid").Success || e.count.Load() != 1 {
		t.Fatal("implicit desktop point from detail")
	}
	request["coordinates"] = "image"
	r = d.call(ctx, "desktop_act", raw(request), "rapid")
	if !r.Success || len(e.Actions) != 2 || e.Actions[1].X != -510 || e.Actions[1].Y != 780 {
		t.Fatalf("detail point did not map back to the original location: %v, %v", e.Actions, r.Items[0]["text"])
	}
	if json.Unmarshal([]byte(r.Items[0]["text"].(string)), &result) != nil || result.Frame.Kind != "full" || result.Frame.Width != 1280 {
		t.Fatal("wide edit should return full window")
	}
	full := d.scopeTool(ctx, "desktop_overview", raw(object{}), panelCall{speed: "rapid", scope: "desktop", stream: st})
	if !full.Success || full.Snapshot.View.Width != 1920 || len(full.foreground) != 0 {
		t.Fatal("explicit full view lost resolution")
	}
	task.prepareInput = false
	if r := d.initialScreen(ctx, task); !r.Success || r.Snapshot.View.Width != 1920 || len(r.foreground) != 0 {
		t.Fatal("reduced the only image")
	}
}
