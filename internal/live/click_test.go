package live

import (
	"context"
	"encoding/json"
	"image"
	"image/draw"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

// Model an animated scene above a row of controls. Only Execute records
// a click, so a change in the scene alone cannot pass the delivery test.
type animatedMenu struct {
	cardEditor
	scene, label, moved, renamed atomic.Bool
	switchOnCapture              atomic.Bool
}

func (m *animatedMenu) Active(ctx context.Context) (platform.Window, error) {
	w, err := m.cardEditor.Active(ctx)
	if m.renamed.Load() {
		w.Title = "Another tab"
	}
	return w, err
}

func (m *animatedMenu) Capture(ctx context.Context, b platform.Rect) (image.Image, error) {
	if m.switchOnCapture.Load() {
		m.switched.Store(true)
	}
	im := image.NewRGBA(image.Rect(0, 0, b.Width, b.Height))
	draw.Draw(im, im.Bounds(), image.White, image.Point{}, draw.Src)
	if m.scene.Load() {
		draw.Draw(im, image.Rect(15, 15, 610, 245), image.Black, image.Point{}, draw.Src)
	}
	x := 320
	if m.moved.Load() {
		x += 200
	}
	draw.Draw(im, image.Rect(x-88, 352, x+88, 408), image.Black, image.Point{}, draw.Src)
	draw.Draw(im, image.Rect(x-48, 375, x+48, 385), image.White, image.Point{}, draw.Src)
	if m.label.Load() {
		im.Set(x+44, 380, image.Black)
	}
	if m.count.Load()%2 != 0 {
		draw.Draw(im, image.Rect(50, 290, 590, 320), image.Black, image.Point{}, draw.Src)
		draw.Draw(im, image.Rect(x+5, 375, x+48, 385), image.Black, image.Point{}, draw.Src)
	}
	return im, ctx.Err()
}

func setupMenu(t *testing.T) (*Desktop, *animatedMenu, object) {
	t.Helper()
	base, _ := testDesktop(t, true)
	menu := &animatedMenu{}
	d, err := Connect(t.Context(), base.svc.Config, menu, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	view := editorView(t, d.call(t.Context(), "desktop_observe", raw(object{}), "rapid"))
	return d, menu, object{"view_id": view, "coordinates": "image", "steps": []object{{"action": "click", "x": 320, "y": 380}}}
}

func changeScene(t *testing.T, d *Desktop, menu *animatedMenu) {
	t.Helper()
	before := d.svc.Observer.Status()
	menu.scene.Store(!menu.scene.Load())
	after, _, err := d.svc.Observer.Next(t.Context(), before.ID, before.Sequence, 3*time.Second)
	if err != nil || after.Sequence <= before.Sequence {
		t.Fatal("fixture did not publish background change", err)
	}
}

func TestPanelClickThroughBackgroundChange(t *testing.T) {
	for _, speed := range []string{"rapid", "fast", "smooth"} {
		t.Run(speed, func(t *testing.T) {
			d, m, args := setupMenu(t)
			changeScene(t, d, m)
			call := panelCall{scope: "mock-window", quick: true, speed: speed}
			start := time.Now()
			r := d.panelTool(t.Context(), "desktop_act", raw(args), call)
			var meta struct {
				Interaction observation.ActionWaitResult `json:"interaction"`
				Completed   int                          `json:"completed_steps"`
			}
			if !r.Success || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &meta) != nil ||
				meta.Completed != 1 || !meta.Interaction.Posted || meta.Interaction.RetryAction ||
				len(m.Actions) != 1 || m.Actions[0].Tool != "mouse_click" || m.Actions[0].X != 320 || m.Actions[0].Y != 380 {
				t.Fatal("stable menu button did not receive exactly one click", r.Items[0]["text"])
			}
			t.Logf("click and visual response in %v", time.Since(start).Round(time.Millisecond))
			if again := d.panelTool(t.Context(), "desktop_act", raw(args), call); again.Success || again.hasImage() || len(m.Actions) != 1 {
				t.Fatal("replayed or refreshed a consumed request")
			}
		})
	}
}

func TestPanelClickUsesEachNewActionView(t *testing.T) {
	d, m, args := setupMenu(t)
	call := panelCall{scope: "mock-window", speed: "rapid", quick: true}
	args["wait_ms"] = 2000
	for i := 1; i <= 5; i++ {
		changeScene(t, d, m)
		r := d.panelTool(t.Context(), "desktop_act", raw(args), call)
		view := editorView(t, r)
		if !r.hasImage() || view == args["view_id"] || len(m.Actions) != i {
			t.Fatalf("step %d lost its image or posted extra input", i)
		}
		args["view_id"] = view
	}
}

func TestPanelClickChangedTargetGetsFreshViewOnly(t *testing.T) {
	for _, change := range []string{"single_pixel", "moved", "background_and_label"} {
		t.Run(change, func(t *testing.T) {
			d, m, args := setupMenu(t)
			if change == "background_and_label" {
				changeScene(t, d, m)
			}
			m.moved.Store(change == "moved")
			m.label.Store(change != "moved")
			old := d.svc.Observer.Status().ID
			call := panelCall{scope: "mock-window", speed: "rapid", quick: true}
			r := d.panelTool(t.Context(), "desktop_act", raw(args), call)
			var meta struct {
				Interaction observation.ActionWaitResult `json:"interaction"`
				Outcome     mcpserver.ActionOutcome      `json:"outcome"`
				Consumed    bool                         `json:"view_consumed"`
			}
			if r.Success || len(m.Actions) != 0 || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &meta) != nil ||
				meta.Interaction.Stage != "click_target_changed" || meta.Interaction.Attempted || meta.Interaction.Posted ||
				meta.Interaction.MayHaveChanged || meta.Outcome.InputMayHavePosted || meta.Outcome.RetryAction || !meta.Consumed {
				t.Fatal("unsafe or unclear rejection", r.Items[0]["text"])
			}
			if !r.hasImage() || len(r.Items) != 3 || d.svc.Observer.Status().ID == old {
				t.Fatal("missing separate pinned observation", r.Items[0]["text"])
			}
			hint := r.Items[1]["text"].(string)
			if !strings.Contains(hint, "No click was sent") || !strings.Contains(hint, "view_id=") || strings.Contains(hint, args["view_id"].(string)) {
				t.Fatal("ambiguous refresh or reused view", hint)
			}
			if again := d.panelTool(t.Context(), "desktop_act", raw(args), call); again.Success || again.hasImage() || len(m.Actions) != 0 {
				t.Fatal("replayed a rejected click or entered a refresh loop")
			}
		})
	}
}

func TestPanelClickKeepsOriginalGuards(t *testing.T) {
	d, m, args := setupMenu(t)
	changeScene(t, d, m)
	click := args["steps"].([]object)[0]
	for _, steps := range [][]object{
		{click, click},
		{{"action": "move", "x": 320, "y": 380}},
		{{"action": "click", "x": 320, "y": 380, "delay_before_ms": 200}},
	} {
		args["steps"] = steps
		r := d.panelTool(t.Context(), "desktop_act", raw(args), panelCall{speed: "rapid", quick: true})
		if r.Success || r.hasImage() || len(m.Actions) != 0 {
			t.Fatal("extended local check to a multi-step, move or delayed request")
		}
	}
	args["steps"] = []object{click}
	m.renamed.Store(true)
	r := d.panelTool(t.Context(), "desktop_act", raw(args), panelCall{speed: "rapid", scope: "mock-window", quick: true})
	if r.Success || r.hasImage() || len(m.Actions) != 0 {
		t.Fatal("followed a changed document")
	}
}

func TestPanelClickTimeoutNeverReplays(t *testing.T) {
	d, m, args := setupMenu(t)
	changeScene(t, d, m)
	m.freeze.Store(true) // The app accepts the event without changing its UI.
	call := panelCall{speed: "rapid", quick: true}
	r := d.panelTool(t.Context(), "desktop_act", raw(args), call)
	var meta struct {
		Interaction observation.ActionWaitResult `json:"interaction"`
		Outcome     mcpserver.ActionOutcome      `json:"outcome"`
	}
	if !r.Success || len(m.Actions) != 1 || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &meta) != nil ||
		!meta.Interaction.Posted || !meta.Interaction.TimedOut || !meta.Outcome.InputMayHavePosted || meta.Outcome.RetryAction ||
		len(r.Items) != 3 || !strings.Contains(r.Items[1]["text"].(string), "Do not retry") {
		t.Fatal("uncertain delivery was confused with an unsent click", r.Items[0]["text"])
	}
	if again := d.panelTool(t.Context(), "desktop_act", raw(args), call); again.Success || again.hasImage() || len(m.Actions) != 1 {
		t.Fatal("replayed a posted click after a visual timeout")
	}
}

func TestPanelClickFocusChangeDuringCapture(t *testing.T) {
	for _, changed := range []bool{false, true} {
		d, m, args := setupMenu(t)
		original := d.svc.Observer.Status().ID
		m.moved.Store(changed)
		m.switchOnCapture.Store(true)
		r := d.panelTool(t.Context(), "desktop_act", raw(args), panelCall{speed: "rapid", quick: true, scope: "mock-window"})
		if !m.switched.Load() || r.Success || r.hasImage() || len(m.Actions) != 0 || d.svc.Observer.Status().ID != original {
			t.Fatal("focus change led to input or an observation of another window", changed)
		}
	}
}
