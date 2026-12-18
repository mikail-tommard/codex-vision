package live

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/draw"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

// Editing a character on a large canvas can affect fewer than 0.1% of
// the sampled pixels. That is not enough to confirm a visual transition.
type textEditor struct {
	cardEditor
	bounds  platform.Rect
	edit    image.Rectangle
	point   *platform.Point
	renamed atomic.Bool
}

func (e *textEditor) InsertionPoint(context.Context, platform.Window) (platform.Point, bool) {
	if e.point == nil {
		return platform.Point{}, false
	}
	return *e.point, true
}

func (e *textEditor) Active(ctx context.Context) (platform.Window, error) {
	w, err := e.cardEditor.Active(ctx)
	w.Bounds = e.bounds
	if e.renamed.Load() {
		w.Title = "A different document"
	}
	return w, err
}

func (e *textEditor) Monitors(ctx context.Context) ([]platform.Monitor, error) {
	w, err := e.Active(ctx)
	return []platform.Monitor{{ID: "editor", Primary: true, Bounds: w.Bounds}}, err
}

func (e *textEditor) Capture(ctx context.Context, r platform.Rect) (image.Image, error) {
	img := image.NewRGBA(image.Rect(0, 0, r.Width, r.Height))
	draw.Draw(img, img.Bounds(), image.White, image.Point{}, draw.Src)
	if e.count.Load() > 0 {
		draw.Draw(img, e.edit, image.Black, image.Point{}, draw.Src)
	}
	return img, ctx.Err()
}
func (e *textEditor) CursorPosition(ctx context.Context) (platform.Point, error) {
	return platform.Point{X: 400, Y: 200}, ctx.Err()
}

func setupTextEditor(t *testing.T, size, divisor int, grants ...string) (*Desktop, *textEditor, string) {
	t.Helper()
	base, _ := testDesktop(t, true)
	cfg := base.svc.Config
	cfg.Allow = append([]string{"keyboard_type"}, grants...)
	// Round up the far edge so the last sampled pixel stays inside the edit.
	side := (size + divisor - 1) / divisor
	e := &textEditor{
		bounds: platform.Rect{Width: 1920 / divisor, Height: 1080 / divisor},
		edit:   image.Rect(0, 0, side, side).Add(image.Pt(240/divisor, 150/divisor)),
	}
	e.posted = make(chan time.Time, 1)
	d, err := Connect(t.Context(), cfg, e, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	r := d.call(t.Context(), "desktop_observe", raw(object{}), "rapid")
	return d, e, editorView(t, r)
}

func TestPanelEditLatency(t *testing.T) {
	for _, tc := range []struct {
		name string
		size int
	}{{"large", 140}, {"character", 12}, {"unchanged", 0}} {
		t.Run(tc.name, func(t *testing.T) {
			d, e, v := setupTextEditor(t, tc.size, editFrameDivisor)
			args := raw(object{"view_id": v, "steps": []object{{"action": "type", "text": "x"}}})
			start := time.Now()
			r := d.panelTool(t.Context(), "desktop_act", args, panelCall{speed: "rapid", quick: true})
			var meta struct {
				Interaction observation.ActionWaitResult `json:"interaction"`
				View        struct {
					ID string `json:"view_id"`
				} `json:"view"`
			}
			if !r.Success || len(e.Actions) != 1 || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &meta) != nil {
				t.Fatal("bad edit", r.Success, len(e.Actions))
			}
			a := meta.Interaction
			t.Logf("%dx%d input to panel result %v, timed_out=%v, image=%v", e.bounds.Width, e.bounds.Height, time.Since(start).Round(time.Millisecond), a.TimedOut, r.hasImage())
			if strings.Contains(r.Items[0]["text"].(string), `"timings":`) || strings.Contains(r.Items[0]["text"].(string), `"observation":`) {
				t.Fatal("local sampling data leaked into model input")
			}
			if !a.Posted || a.RetryAction || a.ResponseVerified || a.TimedOut != (tc.size < 100) {
				t.Fatal(a)
			}
			if !a.TimedOut {
				if !a.OwnChangeObserved || meta.View.ID == "" || len(r.Items) != 2 || !r.hasImage() {
					t.Fatal("stable result needs exactly one image and a new view")
				}
			} else {
				if a.OwnChangeObserved || meta.View.ID != "" || len(r.Items) != 3 || !r.hasImage() {
					t.Fatal("need original timeout and separate fresh observation")
				}
				hint := r.Items[1]["text"].(string)
				if !strings.Contains(hint, "Do not retry") || !strings.Contains(hint, "view_id=") || strings.Contains(hint, v) {
					t.Fatal("missing separate observation")
				}
			}
			if d.call(t.Context(), "desktop_act", args, "rapid").Success || len(e.Actions) != 1 {
				t.Fatal("replayed consumed view")
			}
		})
	}
}

func TestPanelTimeoutGuards(t *testing.T) {
	for _, mode := range []string{"explicit", "region", "focus", "document", "cancel", "disabled", "optout"} {
		t.Run(mode, func(t *testing.T) {
			d, e, v := setupTextEditor(t, 0, editFrameDivisor)
			args := object{"view_id": v, "steps": []object{{"action": "type", "text": "x"}}}
			switch mode {
			case "explicit":
				args["wait_ms"] = 180
			case "region":
				args["watch_region"] = object{"x": 0, "y": 0, "width": 200, "height": 120}
			case "optout":
				args["image_on_timeout"] = false
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			result := make(chan toolReply, 1)
			go func() {
				result <- d.panelTool(ctx, "desktop_act", raw(args), panelCall{speed: "rapid", quick: mode != "disabled"})
			}()
			next(t, e.posted)
			switch mode {
			case "focus":
				e.switched.Store(true)
			case "document":
				e.renamed.Store(true)
			case "cancel":
				cancel()
			}
			r := next(t, result)
			if mode == "optout" {
				f := &frameRequest{scope: "desktop"}
				f.attach(ctx, d, &r)
				if !r.skipPassive || r.sampled || r.hasImage() {
					t.Fatal("sent a full desktop overview after a timeout with images disabled")
				}
			}
			if r.hasImage() || len(e.Actions) != 1 || r.Success != (mode != "focus" && mode != "cancel") {
				t.Fatal("unsafe or unexpected outcome", r.Success, len(e.Actions))
			}
		})
	}
}

func TestSmallEditReview(t *testing.T) {
	for _, mode := range []string{"near", "settle", "far", "no_change", "explicit", "optout", "switched", "document", "missing"} {
		t.Run(mode, func(t *testing.T) {
			size := 15
			if mode == "no_change" {
				size = 0
			}
			d, e, view := setupTextEditor(t, size, editFrameDivisor)
			e.point = &platform.Point{X: e.edit.Min.X, Y: e.edit.Min.Y}
			args := object{"view_id": view, "steps": []object{{"action": "type", "text": "Я"}}}
			switch mode {
			case "far":
				e.point.X += 68
			case "missing":
				e.point = nil
			case "settle":
				args["settle_ms"], args["wait_for"], args["expect"] = 200, nil, nil
			case "explicit":
				args["wait_ms"] = 380
			case "optout":
				args["image_on_timeout"] = false
			}
			out := make(chan toolReply, 1)
			start := time.Now()
			go func() {
				out <- d.panelTool(t.Context(), "desktop_act", raw(args), panelCall{speed: "rapid", quick: true})
			}()
			next(t, e.posted)
			e.switched.Store(mode == "switched")
			e.renamed.Store(mode == "document")
			r := next(t, out)
			t.Logf("%s input to panel %v", mode, time.Since(start).Round(time.Millisecond))
			if len(e.Actions) != 1 {
				t.Fatal("input repeated")
			}
			if mode == "switched" || mode == "document" {
				if r.hasImage() {
					t.Fatal("included wrong document")
				}
				return
			}
			var meta struct {
				Interaction observation.ActionWaitResult `json:"interaction"`
				View        json.RawMessage              `json:"view"`
			}
			if !r.Success || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &meta) != nil {
				t.Fatal("bad edit")
			}
			a := meta.Interaction
			want := mode == "near" || mode == "settle"
			if !a.Posted || a.RetryAction || a.ResponseVerified || a.OwnChangeObserved || a.TimedOut == want ||
				a.NeedsReview != want || (a.Stage == "review_small_edit") != want || meta.View != nil {
				t.Fatal(a)
			}
			if mode == "explicit" || mode == "optout" {
				if r.hasImage() {
					t.Fatal("ignored explicit wait or image policy")
				}
				return
			}
			if len(r.Items) != 3 || !r.hasImage() || !strings.Contains(r.Items[1]["text"].(string), "view_id=") ||
				strings.Contains(r.Items[1]["text"].(string), view) {
				t.Fatal("missing independent image")
			}
		})
	}
}

func TestEditReviewStaysInSelectedWindow(t *testing.T) {
	d, e, view := setupTextEditor(t, 15, editFrameDivisor)
	e.point = &platform.Point{X: e.edit.Min.X, Y: e.edit.Min.Y}
	args := raw(object{"view_id": view, "steps": []object{{"action": "type", "text": "А"}}})
	call := panelCall{scope: "foreign", speed: "rapid", quick: true}
	if r := d.panelTool(t.Context(), "desktop_act", args, call); r.Success || r.hasImage() || len(e.Actions) != 0 {
		t.Fatal("foreign view allowed")
	}
	call.scope = "mock-window"
	r := d.panelTool(t.Context(), "desktop_act", args, call)
	if !r.Success || !r.hasImage() || len(e.Actions) != 1 || !strings.Contains(r.Items[0]["text"].(string), "review_small_edit") {
		t.Fatal("missed pinned view", r.Items[0]["text"])
	}
}

func TestPanelEditWaitModesAndDiagnostics(t *testing.T) {
	for _, tt := range []struct {
		name, speed, mode string
		budget, settle    int
	}{
		{"clickThenType", "rapid", "change", 380, 100},
		{"customSettle", "rapid", "change", 480, 200},
		{"normal", "fast", "change", 780, 200},
		{"explicit", "rapid", "change", 570, 100},
		{"response", "rapid", "response", 3500, 100},
	} {
		t.Run(tt.name, func(t *testing.T) {
			size := 140
			if tt.name == "clickThenType" {
				size = 15
			}
			d, e, view := setupTextEditor(t, size, editFrameDivisor, "mouse_click")
			var logs bytes.Buffer
			d.svc.Log = slog.New(slog.NewJSONHandler(&logs, nil))
			steps := []object{{"action": "type", "text": "privateFixtureWords"}}
			args := object{"view_id": view}
			switch tt.name {
			case "clickThenType":
				steps = append([]object{{"action": "click", "x": e.edit.Min.X, "y": e.edit.Min.Y}}, steps...)
			case "customSettle":
				args["settle_ms"] = 200
				args["expect"], args["image_on_timeout"], args["watch_region"] = nil, nil, nil
			case "explicit":
				args["wait_ms"] = 570
			case "response":
				args["wait_for"] = "response"
			}
			args["steps"] = steps
			r := d.panelTool(t.Context(), "desktop_act", raw(args), panelCall{speed: tt.speed, quick: true})
			if !r.Success || len(e.Actions) != len(steps) || !r.hasImage() {
				t.Fatal("wrong outcome", len(e.Actions), r.Items[0]["text"])
			}
			if strings.Contains(logs.String(), "privateFixtureWords") || strings.Contains(logs.String(), view) {
				t.Fatal("private text or view in timing diagnostics")
			}
			var record struct {
				Tool   string `json:"tool"`
				Mode   string `json:"wait_mode"`
				Budget int    `json:"wait_budget_ms"`
				Settle int    `json:"settle_ms"`
				Stage  string `json:"stage"`
			}
			if err := json.NewDecoder(&logs).Decode(&record); err != nil || record.Tool != "desktop_act" ||
				record.Mode != tt.mode || record.Budget != tt.budget || record.Settle != tt.settle {
				t.Fatal(err, record)
			}
			if tt.name == "clickThenType" && record.Stage != "review_small_edit" {
				t.Fatal("missed click followed by typing", record)
			}
			if tt.name == "response" && record.Stage != "waiting_subsequent_change" {
				t.Fatal("treated a single change as a response", record)
			}
		})
	}
}

func TestRepeatedPanelObservation(t *testing.T) {
	d, e, v := setupTextEditor(t, 12, editFrameDivisor)
	task := turn{quick: true}
	edit := d.panelTool(t.Context(), "desktop_act", raw(object{"view_id": v, "steps": []object{{"action": "type", "text": "x"}}}), panelCall{speed: "rapid", quick: true})
	task.compactObservation(&edit)
	if !edit.hasImage() || edit.imageKey == ([32]byte{}) {
		t.Fatal("missing separate post-action image")
	}
	read := func(wantImage bool) string {
		t.Helper()
		r := d.call(t.Context(), "desktop_observe", raw(object{}), "rapid")
		id := editorView(t, r)
		task.compactObservation(&r)
		if r.hasImage() != wantImage {
			t.Fatalf("want image %v, got %v", wantImage, r.hasImage())
		}
		if !wantImage && !strings.Contains(r.Items[1]["text"].(string), "NEW view_id") {
			t.Fatal("missing fresh view notice")
		}
		return id
	}
	first, second := read(false), read(false)
	if first == second || first == v {
		t.Fatal("stale view reused")
	}
	e.count.Store(0)
	read(true)
	e.renamed.Store(true)
	read(true)
	task.lastImage = [32]byte{}
	read(true)
	task.quick = false
	read(true)
}
