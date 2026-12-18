package live

import (
	"context"
	"errors"
	"image"
	"image/draw"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

type testStream struct {
	revision atomic.Uint64
	copies   atomic.Int32
	closed   atomic.Bool
	white    atomic.Bool
	invalid  atomic.Bool
}

func (s *testStream) Revision(ctx context.Context) (uint64, error) {
	if s.closed.Load() {
		return 0, errors.New("closed")
	}
	return s.revision.Load(), ctx.Err()
}
func (s *testStream) Latest(ctx context.Context) (image.Image, uint64, error) {
	rev, err := s.Revision(ctx)
	if err != nil {
		return nil, 0, err
	}
	s.copies.Add(1)
	if s.invalid.Load() {
		return image.NewRGBA(image.Rect(0, 0, 12, 16)), rev, nil
	}
	im := image.NewRGBA(image.Rect(0, 0, 960, 480))
	if s.white.Load() {
		draw.Draw(im, im.Bounds(), image.White, image.Point{}, draw.Src)
	}
	if rev == 2 {
		draw.Draw(im, image.Rect(12, 14, 13, 28), image.White, image.Point{}, draw.Src)
	}
	return im, rev, nil
}
func (s *testStream) Close() { s.closed.Store(true) }

type streamDesk struct {
	*separateWindows
	source        testStream
	opens         atomic.Int32
	changedLayout atomic.Bool
	focused       atomic.Bool
}

func (f *streamDesk) Active(ctx context.Context) (platform.Window, error) {
	if f.focused.Load() {
		return f.Desktop.Active(ctx)
	}
	return platform.Window{}, errors.New("no visible foreground window")
}
func (f *streamDesk) OpenDisplayStream(ctx context.Context, screens []platform.Monitor) (platform.DisplayStream, error) {
	if len(screens) != 2 || screens[1].Bounds.X != -320 {
		return nil, errors.New("wrong layout")
	}
	f.opens.Add(1)
	return &f.source, ctx.Err()
}
func (f *streamDesk) Monitors(ctx context.Context) ([]platform.Monitor, error) {
	screens, err := f.Desktop.Monitors(ctx)
	if f.changedLayout.Load() {
		screens[0].ID = "replaced"
	}
	return screens, err
}
func (f *streamDesk) LocateImageText(ctx context.Context, im image.Image, label string) (platform.Rect, error) {
	if im.Bounds().Dx() != 960 || label != "docs" {
		return platform.Rect{}, errors.New("text missing")
	}
	return platform.Rect{X: 50, Y: 80, Width: 45, Height: 23}, ctx.Err()
}
func streamDesktop(t *testing.T) (*Desktop, *streamDesk) {
	t.Helper()
	base, s := testDesktop(t, true)
	f := &streamDesk{separateWindows: &separateWindows{synthetic: s}}
	f.source.revision.Store(1)
	d, err := Connect(t.Context(), base.svc.Config, f, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	return d, f
}

func TestReadOnlyFocusFallback(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	observe := func(scope, id string) toolReply {
		return d.scopedCall(ctx, "desktop_observe", raw(object{"window_id": id}), "fast", scope, nil)
	}
	if observe("", "code").Success || observe("code", "mock-window").Success || f.calls+f.displays != 0 {
		t.Fatal("focus error increased sharing")
	}
	for _, scope := range []string{"code", "desktop"} {
		r := observe(scope, "code")
		if !r.Success || r.Snapshot == nil || r.Snapshot.Window == nil || r.Snapshot.Window.ID != "code" || len(r.initialImage()) != 2 || !strings.Contains(r.Items[0]["text"].(string), "read_only") {
			t.Fatal("missing authorized window", r.Items[0])
		}
	}
	if f.displays != 0 || f.calls != 2 {
		t.Fatal("did not isolate the authorized window")
	}
	f.focused.Store(true)
	d.svc.RecheckPanelFocus(ctx)
	if d.call(ctx, "desktop_observe", raw(object{}), "fast").Success {
		t.Fatal("unrelated foreground window cleared the recovery guard")
	}
}

func TestFirstMissingForegroundKeepsRequestedFocusAvailable(t *testing.T) {
	for _, tc := range []struct {
		name, scope, id    string
		first, grant, hint bool
	}{
		{"foreground", "", "", true, true, true},
		{"shared desktop", "desktop", "", true, true, true},
		{"no grant", "desktop", "", true, false, false},
		{"later call", "desktop", "", false, true, false},
		{"pinned", "code", "", true, true, false},
		{"specific target", "desktop", "code", true, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d, f := streamDesktop(t)
			if tc.grant {
				cfg := d.svc.Config
				// Focus is independent of permission for clicks or typing.
				cfg.Allow = []string{"window_focus"}
				cfg.LocalApproval = false
				withFocus, err := Connect(t.Context(), cfg, f, d.svc.Log)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(withFocus.Close)
				d = withFocus
			}
			call := panelCall{speed: "rapid", scope: tc.scope, first: tc.first}
			args := raw(object{})
			if tc.id != "" {
				args = raw(object{"window_id": tc.id})
			}
			result := d.panelTool(t.Context(), "desktop_observe", args, call)
			hint := result.Items[0]["text"].(string)
			if strings.Contains(hint, "call window_focus once") != tc.hint ||
				result.Success != (tc.scope != "") || len(f.Actions) != 0 {
				t.Fatal("wrong advice or unsolicited input", hint)
			}
			if tc.scope == "" && (f.displays != 0 || f.calls != 0) ||
				tc.scope != "" && (result.Snapshot == nil || !strings.Contains(hint, "read_only")) {
				t.Fatal("fallback changed sharing scope")
			}
			if tc.hint {
				// A second consecutive failure latches the server's recovery
				// guard even if the next request starts a new turn.
				blocked := d.panelTool(t.Context(), "desktop_observe", args, call)
				if strings.Contains(blocked.Items[0]["text"].(string), "call window_focus once") || len(f.Actions) != 0 {
					t.Fatal("offered a switch during focus recovery")
				}
			}
		})
	}
}

type focusableStreamDesk struct{ *streamDesk }

func (f *focusableStreamDesk) Execute(ctx context.Context, action platform.Action) error {
	if err := f.Desktop.Execute(ctx, action); err != nil {
		return err
	}
	if action.Tool == "window_focus" && action.WindowID == "mock-window" {
		f.focused.Store(true)
	}
	return nil
}

func TestLiveFocusFromInventoryAfterMissingForeground(t *testing.T) {
	base, screen := streamDesktop(t)
	cfg := base.svc.Config
	cfg.Allow = append(cfg.Allow, "window_focus")
	d, err := Connect(t.Context(), cfg, &focusableStreamDesk{screen}, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	p := dialogue(t, d)
	p.commands <- command{Type: "live_start", Scope: "desktop"}
	p.ticks <- time.Now()
	p.wait(t, "live_ready")
	p.commands <- command{Type: "submit", Text: "Верни фокус в mock", Scope: "desktop", Live: true, Quick: true, Speed: "rapid"}
	input := p.accept(t, "thread", "switch")
	if len(input) != 3 || !strings.Contains(input[0]["text"].(string), "mock-window") {
		t.Fatal("expected inventory only, without an active input view")
	}
	invoke := func(id, tool string, args object) toolReply {
		t.Helper()
		p.in <- packet{ID: raw(id), Method: "item/tool/call", Params: raw(object{
			"threadId": "thread", "turnId": "switch", "callId": id, "tool": tool, "arguments": args,
		})}
		return next(t, p.out)["result"].(toolReply)
	}
	inventory := invoke("list", "window_list", object{})
	if !inventory.Success || !strings.Contains(inventory.Items[0]["text"].(string), "mock-window") {
		t.Fatal("missing window inventory before focus")
	}
	first := invoke("read", "desktop_observe", object{})
	if !strings.Contains(first.Items[0]["text"].(string), "call window_focus once") || len(screen.Actions) != 0 {
		t.Fatal("initial read lost focus path or attempted input")
	}
	focused := invoke("focus", "window_focus", object{"window_id": "mock-window"})
	if !focused.Success || !focused.hasImage() || len(screen.Actions) != 1 || screen.Actions[0].Tool != "window_focus" ||
		!strings.Contains(focused.Items[1]["text"].(string), "window_id=mock-window") {
		t.Fatal("missing verified foreground view after a requested switch", focused.Items[0])
	}
	screen.focused.Store(false)
	lost := invoke("lost", "desktop_observe", object{})
	if strings.Contains(lost.Items[0]["text"].(string), "call window_focus once") || len(screen.Actions) != 1 {
		t.Fatal("suggested stealing focus back after a switch")
	}
	p.complete("thread", "switch", "ответ", 3000)
	p.wait(t, "done")
}

func TestForegroundRestoredBetweenRequestAndFirstTool(t *testing.T) {
	d, screen := streamDesktop(t)
	for range 2 {
		if d.call(t.Context(), "desktop_observe", raw(object{}), "rapid").Success {
			t.Fatal("expected a foreground gap")
		}
	}
	d.svc.RecheckPanelFocus(t.Context())
	screen.focused.Store(true)
	call := panelCall{scope: "desktop", speed: "rapid"}
	stale := d.panelTool(t.Context(), "desktop_observe", raw(object{}), call)
	if !stale.Success || stale.Snapshot == nil {
		t.Fatal("a later call should retain the read-only fallback")
	}
	call.first = true
	fresh := d.panelTool(t.Context(), "desktop_observe", raw(object{}), call)
	if !fresh.Success || fresh.Snapshot != nil || !fresh.hasImage() || len(screen.Actions) != 0 {
		t.Fatal("first tool missed the restored foreground or attempted input")
	}
}

func TestFocusLossWithActiveStream(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	st, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fromStream := func() toolReply {
		return d.scopeTool(ctx, "desktop_observe", raw(object{}), panelCall{speed: "fast", scope: "desktop", stream: st})
	}
	f.focused.Store(true)
	if !fromStream().Success || d.svc.Observer.Status().State != "running" {
		t.Fatal("missing original observation")
	}
	f.focused.Store(false)
	before := f.displays
	r := fromStream()
	if !r.Success || r.Snapshot == nil || r.Snapshot.Sequence != 1 || d.svc.Observer.Status().State == "running" || f.displays != before {
		t.Fatal("failed to invalidate old view or use live frame", r.Items[0])
	}
	args := raw(object{"view_id": r.Snapshot.ID, "steps": []object{{"action": "click", "x": 100, "y": 100}}})
	if d.scopeTool(ctx, "desktop_act", args, panelCall{speed: "rapid", scope: "desktop", shot: r.Snapshot, stream: st}).Success || len(f.Actions) != 0 {
		t.Fatal("live frame authorized input")
	}
	if second := fromStream(); !second.Success || second.Snapshot == nil || second.Snapshot.Sequence != 1 {
		t.Fatal("repeated focus failure blocked the shared frame")
	}
	f.focused.Store(true)
	if d.call(ctx, "desktop_observe", raw(object{}), "fast").Success {
		t.Fatal("stream read cleared the recovery guard")
	}
	d.svc.RecheckPanelFocus(ctx)
	if !d.call(ctx, "desktop_observe", raw(object{}), "fast").Success {
		t.Fatal("new human request could not verify restored focus")
	}
}

func TestStreamCurrentFrameAndOCR(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	if d.scopedCall(ctx, "live_start", raw(object{}), "rapid", "desktop", nil).Success || f.opens.Load() != 0 {
		t.Fatal("model could activate live")
	}
	st, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	first, err := st.Snapshot(ctx, nil)
	if err != nil || first.Sequence != 1 || len(first.Image) == 0 || first.View.Bounds.X != -320 {
		t.Fatal("first frame", err)
	}
	f.source.revision.Store(2)
	again, err := st.Snapshot(ctx, first)
	if err != nil || again.Sequence != 2 || len(again.Image) != 0 || again.ID != "" {
		t.Fatal("caret triggered an encode", err)
	}
	f.source.white.Store(true)
	f.source.revision.Store(3)
	latest, err := st.Snapshot(ctx, first)
	if err != nil || latest.Sequence != 3 || latest.Digest == first.Digest || len(latest.Image) == 0 {
		t.Fatal("change not encoded", err)
	}
	hint := d.quickOn(ctx, parseShortcut("Покажи папку докс", true, false), "rapid", st)
	if !hint.Success || len(hint.Marks) != 1 || hint.Marks[0].X != -270 || hint.Marks[0].Y != 80 || len(f.Actions) != 0 || f.displays != 0 {
		t.Fatal("live text highlight", hint)
	}
	if _, err := st.LocateText(ctx, "docs\n"); err == nil {
		t.Fatal("control character permitted")
	}
	f.source.invalid.Store(true)
	if _, err := st.Snapshot(ctx, nil); err == nil {
		t.Fatal("invalid dimensions")
	}
	f.source.invalid.Store(false)
	f.changedLayout.Store(true)
	if _, err := st.Snapshot(ctx, nil); err == nil {
		t.Fatal("accepted a replacement display")
	}
	if _, err := st.LocateText(ctx, "docs"); err == nil {
		t.Fatal("OCR after display change")
	}
	f.changedLayout.Store(false)
	d.svc.Session.Stop()
	if _, err := st.Revision(ctx); err == nil {
		t.Fatal("retained capture on stop")
	}
	if _, err := st.Snapshot(ctx, nil); err == nil {
		t.Fatal("retained frame on stop")
	}
	st.Close()
	if !f.source.closed.Load() {
		t.Fatal("native source still running")
	}
}

func TestLiveExplicitScopeAndRepeatTurns(t *testing.T) {
	d, f := streamDesktop(t)
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui := make(chan packet, 8), make(chan object, 16), make(chan object, 64)
	commands, exit := make(chan command, 8), make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
	event := func(name string) {
		t.Helper()
		for {
			x := next(t, ui)
			if x["type"] == name {
				return
			}
			if x["type"] == "error" || x["type"] == "warning" {
				t.Fatal("unexpected event", x)
			}
		}
	}
	event("ready")
	commands <- command{Type: "live_start", Scope: "code"}
	event("warning")
	task := command{Type: "submit", Live: true, Scope: "desktop", Text: "Что видно в VS Code?"}
	commands <- task
	event("error")
	if len(out) != 0 || f.opens.Load() != 0 {
		t.Fatal("unauthorized capture")
	}
	commands <- command{Type: "live_start", Scope: "desktop"}
	event("live_ready")
	commands <- command{Type: "submit", Scope: "desktop", Text: "unexpected"}
	event("error")
	if len(out) != 0 || f.source.copies.Load() != 0 || f.opens.Load() != 1 {
		t.Fatal("idle capture reached model")
	}
	commands <- task
	start := next(t, out)
	items := start["params"].(object)["input"].([]object)
	if start["method"] != "turn/start" || len(items) != 3 || !strings.Contains(items[0]["text"].(string), `"stream_frame":1`) || items[1]["type"] != "image" {
		t.Fatal("missing initial live image")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	// Cross the old timer boundary with a changing desktop. A passive
	// turn/steer would interrupt the first model response before it acts.
	for revision := uint64(2); revision <= 5; revision++ {
		f.source.white.Store(true)
		f.source.revision.Store(revision)
		select {
		case u := <-out:
			t.Fatal("frame interrupted generation", u["method"])
		case <-time.After(475 * time.Millisecond):
		}
	}
	if f.source.copies.Load() != 1 {
		t.Fatal("queued intermediate images during generation")
	}
	in <- packet{ID: raw(24), Method: "item/tool/call", Params: raw(object{"threadId": "thread", "turnId": "one", "callId": "windows", "tool": "window_list", "arguments": object{}})}
	frame := next(t, out)
	result, ok := frame["result"].(toolReply)
	if !ok || !result.Success || len(result.Items) != 3 || !strings.Contains(result.Items[1]["text"].(string), `"stream_frame":5`) || result.Items[2]["type"] != "inputImage" {
		t.Fatal("latest image missing from the requested tool result")
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	event("done")
	if f.source.closed.Load() {
		t.Fatal("producer died with task")
	}
	f.source.revision.Store(6)
	time.Sleep(750 * time.Millisecond)
	if len(out) != 0 || f.source.copies.Load() != 2 {
		t.Fatal("screen copied or sent during idle period")
	}
	commands <- task
	another := next(t, out)
	if another["method"] != "turn/start" || f.opens.Load() != 1 || !strings.Contains(another["params"].(object)["input"].([]object)[0]["text"].(string), `"stream_frame":6`) {
		t.Fatal("stream not reused or second task did not get latest frame")
	}
	in <- packet{ID: raw(2), Result: raw(object{"turn": object{"id": "two"}})}
	commands <- command{Type: "cancel_task"}
	if next(t, out)["method"] != "turn/interrupt" {
		t.Fatal("no interrupt")
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "two", "status": "interrupted"}})}
	event("stopped")
	if f.source.closed.Load() {
		t.Fatal("manual takeover ended local stream")
	}
	commands <- command{Type: "live_stop"}
	event("live_stopped")
	if !f.source.closed.Load() || len(f.Actions) != 0 {
		t.Fatal("stop failed")
	}
	commands <- task
	event("error")
	if len(out) != 0 {
		t.Fatal("submit survived live stop")
	}
}

func TestStreamBudgetAndLifetime(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	d.svc.Config.Images = false
	if _, err := d.svc.OpenLiveStream(ctx); err == nil || f.opens.Load() != 0 {
		t.Fatal("images disabled but capture started")
	}
	d.svc.Config.Images = true
	d.svc.Config.MaxPerTask = 2
	stream, err := d.svc.OpenLiveStream(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := d.svc.OpenLiveStream(ctx); err == nil || f.opens.Load() != 1 {
		t.Fatal("two native sources opened for a single panel")
	}
	if _, err := stream.Snapshot(ctx, nil); err == nil || f.source.copies.Load() != 0 {
		t.Fatal("budget bypassed by stream")
	}
	if _, err := stream.LocateText(ctx, "docs"); err == nil || f.source.copies.Load() != 0 {
		t.Fatal("budget bypassed by local search")
	}
	if _, _, err := stream.VideoText(ctx, playerCrop, 0); err == nil || f.source.copies.Load() != 0 {
		t.Fatal("budget bypassed by video text")
	}
	d.svc.Close()
	if !f.source.closed.Load() {
		t.Fatal("stream survived service close")
	}
}

func TestIdleStreamStops(t *testing.T) {
	for _, reason := range []string{"disconnect", "layout", "stop", "permission"} {
		t.Run(reason, func(t *testing.T) {
			d, f := streamDesktop(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			commands := make(chan command, 1)
			ui, exit := make(chan object, 6), make(chan error, 1)
			go func() {
				exit <- interact(ctx, &link{ctx: ctx}, "thread", d, commands, func(v object) { ui <- v })
			}()
			commands <- command{Type: "live_start", Scope: "desktop"}
			if next(t, ui)["type"] != "ready" || next(t, ui)["type"] != "live_ready" {
				t.Fatal("not started")
			}
			switch reason {
			case "disconnect":
				cancel()
			case "layout":
				f.changedLayout.Store(true)
			case "stop":
				d.svc.Session.Stop()
			case "permission":
				f.source.revision.Store(0)
			}
			if err := next(t, exit); err == nil || !f.source.closed.Load() || f.source.copies.Load() != 0 {
				t.Fatal("idle stream was not released safely", err)
			}
		})
	}
}
