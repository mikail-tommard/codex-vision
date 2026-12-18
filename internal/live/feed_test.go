package live

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestRapidChangeWaitPreservesDeadlinesAndChecks(t *testing.T) {
	for _, tt := range []struct {
		args object
		fast bool
	}{
		{object{}, true},
		{object{"wait_for": "change", "wait_ms": 0, "settle_ms": 0}, true},
		{object{"settle_ms": 100, "image_on_timeout": true}, true},
		{object{"settle_ms": 200}, true},
		{object{"settle_ms": 350}, true},
		{object{"settle_ms": 50}, false},
		{object{"settle_ms": "200"}, false},
		{object{"image_on_timeout": false}, true},
		{object{"wait_for": "response"}, false},
		{object{"ready_when": object{}}, false},
		{object{"expect": object{}}, false},
		{object{"watch_region": object{}}, false},
		{object{"wait_ms": 1400}, false},
		{object{"settle_ms": 450}, false},
	} {
		var args map[string]json.RawMessage
		if err := json.Unmarshal(raw(tt.args), &args); err != nil || rapidChangeWait(args) != tt.fast {
			t.Fatal(tt, err)
		}
	}
}

func TestLiveDesktopSchemaUsesHostTimingDefaults(t *testing.T) {
	d, _ := testDesktop(t, true)
	for _, tool := range d.tools {
		if tool["name"] != "desktop_act" {
			continue
		}
		var definition struct {
			Properties map[string]json.RawMessage `json:"properties"`
		}
		if json.Unmarshal(raw(tool["inputSchema"]), &definition) != nil {
			t.Fatal("missing schema")
		}
		for _, k := range []string{"settle_ms", "motion", "refocus"} {
			if definition.Properties[k] != nil {
				t.Fatal("unexpected host setting", k)
			}
		}
		for _, k := range []string{"wait_ms", "wait_for", "ready_when", "expect", "steps", "view_id"} {
			if definition.Properties[k] == nil {
				t.Fatal("removed action control", k)
			}
		}
		return
	}
	t.Fatal("desktop_act missing")
}

func TestRapidWaitKeepsExplicitAndVerifiedActions(t *testing.T) {
	for _, tt := range []struct {
		args         object
		speed        string
		wait, settle int
	}{
		{object{}, "rapid", 1100, 100},
		{object{"wait_for": "response"}, "rapid", 3500, 100},
		{object{"ready_when": object{}}, "rapid", 3500, 100},
		{object{"expect": object{}}, "rapid", 3500, 100},
		{object{"expect": object{}, "settle_ms": float64(0), "wait_ms": nil}, "rapid", 3500, 100},
		{object{"wait_for": "response", "wait_ms": 0, "settle_ms": nil}, "rapid", 3500, 100},
		{object{"wait_ms": 4000, "settle_ms": 500}, "rapid", 4000, 500},
		{object{}, "fast", 3500, 200},
		{object{}, "smooth", 3500, 350},
	} {
		actionTiming(tt.args, tt.speed, 5000)
		if tt.args["wait_ms"] != tt.wait || tt.args["settle_ms"] != tt.settle {
			t.Fatal(tt)
		}
	}
}

func TestRapidLiveStartsWithSeparateActionView(t *testing.T) {
	d, f := streamDesktop(t)
	f.focused.Store(true)
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui := make(chan packet, 8), make(chan object, 8), make(chan object, 32)
	commands, exit := make(chan command, 4), make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(e object) { ui <- e })
	}()
	defer func() { cancel(); next(t, exit) }()
	commands <- command{Type: "live_start", Scope: "desktop"}
	if next(t, ui)["type"] != "ready" || next(t, ui)["type"] != "live_ready" {
		t.Fatal("live start")
	}
	c := command{Type: "submit", Text: "Сделай дизайн в этом окне", Scope: "desktop", Live: true, Quick: true, Speed: "rapid"}
	commands <- c
	start := next(t, out)
	input := start["params"].(object)["input"].([]object)
	if len(input) != 5 || !strings.Contains(input[0]["text"].(string), "read_only") || input[1]["type"] != "image" ||
		input[3]["type"] != "image" || input[4]["text"] != c.Text || len(f.Actions) != 0 {
		t.Fatal("expected overview, fresh foreground and request without any input", len(input))
	}
	_, rest, found := strings.Cut(input[2]["text"].(string), "view_id=")
	view, _, _ := strings.Cut(rest, " ")
	if !found || view == "" || strings.Contains(input[0]["text"].(string), view) {
		t.Fatal("missing independent foreground view")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	// Simulate a streaming tool call before a final answer. These two
	// predictable steps must use exactly one foreground observation.
	in <- packet{ID: raw(42), Method: "item/tool/call", Params: raw(object{
		"threadId": "thread", "turnId": "one", "callId": "first", "tool": "desktop_act",
		"arguments": object{"view_id": view, "coordinates": "image", "wait_ms": 450,
			"steps": []object{{"action": "move", "x": 40, "y": 100}, {"action": "click", "x": 110, "y": 90}}},
	})}
	response := next(t, out)
	r, ok := response["result"].(toolReply)
	if !ok || !r.Success || len(f.Actions) != 2 || f.Actions[0].Tool != "mouse_move" ||
		f.Actions[1].Tool != "mouse_click" || f.Actions[1].X != 110 || f.Actions[1].Y != 90 {
		t.Fatal("first streamed batch failed", r.Success, len(f.Actions))
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	for next(t, ui)["type"] != "done" {
	}
	c.Quick = false
	commands <- c
	if got := next(t, out)["params"].(object)["input"].([]object); len(got) != 3 {
		t.Fatal("foreground prefetch despite quick commands being off")
	}
}

func TestOptionalForegroundRequiresConfirmedTarget(t *testing.T) {
	d, f := streamDesktop(t)
	ctx := t.Context()
	if len(d.foregroundView(ctx, "", "rapid")) > 0 {
		t.Fatal("borrowed an action view despite failed focus")
	}
	f.focused.Store(true)
	r := message(true, "focus")
	d.afterFocus(ctx, raw(object{"window_id": "other-window"}), "rapid", &r)
	if r.hasImage() {
		t.Fatal("used the wrong foreground window")
	}
	d.afterFocus(ctx, raw(object{"window_id": "mock-window"}), "rapid", &r)
	if !r.hasImage() || len(r.Items) != 3 || !strings.Contains(r.Items[1]["text"].(string), "desktop_observe") {
		t.Fatal("missing own view after a confirmed focus")
	}
	task := turn{quick: true}
	task.compactObservation(&r)
	nextRead := d.call(ctx, "desktop_observe", raw(object{}), "rapid")
	task.compactObservation(&nextRead)
	if !nextRead.Success || nextRead.hasImage() || len(nextRead.Items) != 2 || !strings.Contains(nextRead.Items[1]["text"].(string), "NEW view_id") {
		t.Fatal("resent identical pixels from the newly focused window")
	}
	d.svc.Config.AllowedProcesses = []string{"different.exe"}
	if len(d.foregroundView(ctx, "", "rapid")) > 0 || len(f.Actions) != 0 {
		t.Fatal("prepared a disallowed app")
	}
	guide, _ := testDesktop(t, false)
	if len(guide.foregroundView(ctx, "", "rapid")) > 0 {
		t.Fatal("prepared input in guide mode")
	}
}

func TestInitialForegroundIsNotSentTwice(t *testing.T) {
	d, screen := streamDesktop(t)
	screen.focused.Store(true)
	p := dialogue(t, d)
	p.commands <- command{Type: "live_start", Scope: "desktop"}
	p.ticks <- time.Now()
	p.wait(t, "live_ready")
	p.commands <- command{Type: "submit", Text: "Проверь окно", Scope: "desktop", Live: true, Quick: true, Speed: "rapid"}
	input := p.accept(t, "thread", "first")
	if len(input) != 5 || input[3]["type"] != "image" {
		t.Fatal("no initial foreground")
	}
	p.in <- packet{ID: raw(41), Method: "item/tool/call", Params: raw(object{
		"threadId": "thread", "turnId": "first", "callId": "check", "tool": "desktop_observe", "arguments": object{},
	})}
	r := next(t, p.out)["result"].(toolReply)
	if !r.Success || len(r.Items) != 2 || r.hasImage() || !strings.Contains(r.Items[1]["text"].(string), "NEW view_id") {
		t.Fatal("an identical initial foreground image was resent")
	}
	var fresh struct {
		View struct {
			ID string `json:"view_id"`
		} `json:"view"`
	}
	if json.Unmarshal([]byte(r.Items[0]["text"].(string)), &fresh) != nil || fresh.View.ID == "" ||
		strings.Contains(input[2]["text"].(string), fresh.View.ID) || len(screen.Actions) != 0 {
		t.Fatal("must refresh the view and keep the original pixels")
	}
	p.complete("thread", "first", "ответ", 3000)
	p.wait(t, "done")
}

func TestResultFeedIsBoundedAndNeverDuplicatesActionImage(t *testing.T) {
	d, f := streamDesktop(t)
	stream, err := d.svc.OpenLiveStream(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	first := d.screenFrom(t.Context(), "desktop", stream, nil)
	task := turn{scope: "desktop", stream: stream, feed: true, snapshot: first.Snapshot, after: 1}
	f.source.revision.Store(2)
	own := message(true, "verified")
	own.Items = append(own.Items, object{"type": "inputImage", "imageUrl": "already fresh"})
	task.frameForResult().attach(t.Context(), d, &own)
	if len(own.Items) != 2 || f.source.copies.Load() != 1 {
		t.Fatal("duplicated a fresh tool image")
	}
	text := message(true, "list")
	task.frameForResult().attach(t.Context(), d, &text)
	if task.recordFrame(text, d) || task.snapshot != first.Snapshot || task.after != 2 || f.source.copies.Load() != 2 {
		t.Fatal("blinking caret became a new view or invalidated the previous one")
	}
	f.source.white.Store(true)
	f.source.revision.Store(3)
	r := message(true, "list")
	task.frameForResult().attach(t.Context(), d, &r)
	if r.hasImage() {
		t.Fatal("unthrottled additional visual")
	}
	task.lastFeed = time.Time{}
	cancelled, cancel := context.WithCancel(t.Context())
	cancel()
	task.frameForResult().attach(cancelled, d, &r)
	if r.hasImage() || f.source.copies.Load() != 2 {
		t.Fatal("cancelled observation still read pixels")
	}
	task.frameForResult().attach(t.Context(), d, &r)
	if !task.recordFrame(r, d) || task.after != 3 || !r.hasImage() || f.source.copies.Load() != 3 {
		t.Fatal("no new frame at the next result")
	}
	task.holding = true
	if task.frameForResult() != nil {
		t.Fatal("held turn allowed capture")
	}
	limited := turn{scope: "desktop", feed: true, frames: 12}
	if limited.frameForResult() != nil {
		t.Fatal("auto-frame limit ignored")
	}
}
