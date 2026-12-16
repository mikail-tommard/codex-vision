package live

import (
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/draw"
	"strings"
	"testing"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

func TestAssistCanClickFromFreshImage(t *testing.T) {
	d, s := testDesktop(t, true)
	call := func(name string, args object) toolReply {
		return d.scopedCall(t.Context(), name, raw(args), "rapid", "mock-window", nil)
	}
	observed := call("desktop_observe", object{})
	if !observed.Success || len(observed.Items) != 2 || observed.Items[1]["type"] != "inputImage" {
		t.Fatal("expected foreground image", observed.Success, len(observed.Items))
	}
	var response struct {
		View struct {
			ID string `json:"view_id"`
		} `json:"view"`
		Completed   int                          `json:"completed_steps"`
		Interaction observation.ActionWaitResult `json:"interaction"`
	}
	if err := json.Unmarshal([]byte(observed.Items[0]["text"].(string)), &response); err != nil || response.View.ID == "" {
		t.Fatal("missing foreground view", err)
	}
	args := object{"view_id": response.View.ID, "coordinates": "image", "steps": []object{
		{"action": "click", "x": 100, "y": 120, "button": "left"},
	}, "wait_ms": 500, "settle_ms": 125}
	clicked := call("desktop_act", args)
	if !clicked.Success || json.Unmarshal([]byte(clicked.Items[0]["text"].(string)), &response) != nil ||
		response.Completed != 1 || !response.Interaction.Posted || response.Interaction.RetryAction {
		t.Fatal("click not acknowledged", clicked.Items[0])
	}
	if call("desktop_act", args).Success || len(s.Actions) != 1 {
		t.Fatal("consumed view allowed replay", s.Actions)
	}
	if a := s.Actions[0]; a.Tool != "mouse_click" || a.X != 100 || a.Y != 120 || a.Button != "left" || a.Motion != "rapid" {
		t.Fatal("wrong click target", a)
	}
}

func TestEditorStripNotOfferedAsSeparateWindow(t *testing.T) {
	editor := platform.Window{ID: "editor", Process: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron",
		Bounds: platform.Rect{Width: 1680, Height: 1050}, Title: "Project"}
	strip := editor
	strip.ID, strip.Title, strip.Bounds.Height = "strip", "", 44
	if got := windowsForPanel([]platform.Window{strip, editor}, true); len(got) != 1 || got[0].ID != editor.ID {
		t.Fatal("duplicate editor", got)
	}
	if got := windowsForPanel([]platform.Window{strip}, false); len(got) != 1 {
		t.Fatal("lost the only application window")
	}
	strip.Title = "Floating tool"
	if got := windowsForPanel([]platform.Window{strip, editor}, true); len(got) != 2 {
		t.Fatal("lost a named utility window")
	}
}

type separateWindows struct {
	*synthetic
	calls       int
	displays    int
	gone        bool
	unavailable bool
}

func (s *separateWindows) Windows(ctx context.Context) ([]platform.Window, error) {
	windows, err := s.Desktop.Windows(ctx)
	if err != nil || s.gone {
		return windows, err
	}
	onScreen := false
	return append(windows, platform.Window{
		ID: "code", Process: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron",
		Bounds: platform.Rect{X: 10, Y: 80, Width: 280, Height: 140}, Title: "untrusted-secret-title", OnScreen: &onScreen,
	}), nil
}
func (s *separateWindows) Capture(ctx context.Context, bounds platform.Rect) (image.Image, error) {
	s.displays++
	return s.synthetic.Capture(ctx, bounds)
}
func (s *separateWindows) CaptureWindow(ctx context.Context, w platform.Window) (image.Image, error) {
	s.calls++
	if w.ID != "code" || s.unavailable {
		return nil, context.Canceled
	}
	im := image.NewRGBA(image.Rect(0, 0, w.Bounds.Width, w.Bounds.Height))
	draw.Draw(im, im.Bounds(), image.White, image.Point{}, draw.Src)
	im.Set(40, 40, color.Black)
	return im, ctx.Err()
}
func TestLiveScreenSeparation(t *testing.T) {
	d, s := testDesktop(t, true)
	f := &separateWindows{synthetic: s}
	panel, err := Connect(t.Context(), d.svc.Config, f, d.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	defer panel.Close()
	call := func(name, scope, window string) toolReply {
		return panel.scopedCall(t.Context(), name, raw(object{"window_id": window}), "rapid", scope, nil)
	}
	for _, test := range []struct{ name, scope, id string }{
		{"desktop_overview", "", ""},
		{"desktop_overview", "code", ""},
		{"window_snapshot", "", "code"},
		{"window_snapshot", "other", "code"},
		{"window_snapshot", "desktop", "desktop"},
		{"desktop_observe", "code", "mock-window"},
	} {
		if call(test.name, test.scope, test.id).Success {
			t.Fatal("scope escalation", test)
		}
	}
	if f.calls != 0 || f.displays != 0 {
		t.Fatal("captured without authorization")
	}
	list, err := panel.windows(t.Context())
	if err != nil || len(list) != 2 || list[1].App != "Visual Studio Code" || list[1].OnScreen == nil || *list[1].OnScreen {
		t.Fatal("missing background app", list, err)
	}
	all := call("desktop_overview", "desktop", "")
	input := all.initialImage()
	if !all.Success || len(input) != 2 || f.displays != 1 || f.calls != 0 {
		t.Fatal("overview missing")
	}
	info := input[0]["text"].(string)
	if !strings.Contains(info, "Visual Studio Code") || strings.Contains(info, "untrusted-secret-title") || strings.Contains(info, "/Applications/") {
		t.Fatal("unexpected overview metadata")
	}
	shot := all.Snapshot
	if shot.View.Width != 960 || shot.View.Height != 480 || shot.View.Bounds.X != -320 {
		t.Fatal("multi display geometry", shot.View)
	}
	marks := raw(object{"view_id": shot.ID, "marks": []mark{{Kind: "pointer", X: 480, Y: 240}}})
	m := panel.scopedCall(t.Context(), "vision_mark", marks, "rapid", "desktop", shot)
	if !m.Success || m.Marks[0].X != 160 || m.Marks[0].Y != 240 {
		t.Fatal("projection", m)
	}
	forbidden := raw(object{"view_id": shot.ID, "steps": []object{{"action": "click", "x": 100, "y": 100}}})
	if panel.scopedCall(t.Context(), "desktop_act", forbidden, "rapid", "desktop", shot).Success || len(s.Actions) != 0 {
		t.Fatal("overview authorized input")
	}
	single := call("window_snapshot", "code", "code")
	if !single.Success || single.Snapshot.Window.ID != "code" || f.calls != 1 || f.displays != 1 {
		t.Fatal("wrong isolated image")
	}
	marks = raw(object{"view_id": single.Snapshot.ID, "marks": []mark{{Kind: "pointer", X: 2, Y: 4}}})
	if panel.scopedCall(t.Context(), "vision_mark", marks, "rapid", "code", single.Snapshot).Success {
		t.Fatal("drew on top of another app")
	}
	f.unavailable = true
	if call("window_snapshot", "desktop", "code").Success || f.displays != 1 {
		t.Fatal("unavailable window fell back to desktop")
	}
	f.gone = true
	if call("window_snapshot", "code", "code").Success || f.calls != 2 {
		t.Fatal("stale window")
	}
	panel.svc.Session.Stop()
	if call("desktop_overview", "desktop", "").Success || f.displays != 1 {
		t.Fatal("captured after stop")
	}
}

func TestOverviewStartAndInventory(t *testing.T) {
	d, _ := testDesktop(t, false)
	ctx, cancel := context.WithCancel(t.Context())
	in := make(chan packet, 8)
	out, ui, commands := make(chan object, 8), make(chan object, 16), make(chan command, 8)
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
	next(t, ui)
	commands <- command{Type: "windows"}
	if v := next(t, ui); v["type"] != "windows" || len(out) > 0 {
		t.Fatal("window picker called the model", v)
	}
	commands <- command{Type: "submit", Text: "show all", Scope: "desktop", Feed: false}
	p := next(t, out)
	items := p["params"].(object)["input"].([]object)
	if p["method"] != "turn/start" || len(items) != 3 || !strings.Contains(items[0]["text"].(string), `"scope":"desktop"`) || items[1]["type"] != "image" {
		t.Fatal("wrong initial scope")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "turn"}})}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "turn", "status": "completed"}})}
	for next(t, ui)["type"] != "done" {
	}
	commands <- command{Type: "submit", Text: "another request"}
	p = next(t, out)
	if len(p["params"].(object)["input"].([]object)) != 1 {
		t.Fatal("new task inherited broad capture")
	}
}
