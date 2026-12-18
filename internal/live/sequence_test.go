package live

import (
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/draw"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/platform/mock"
)

// A keypress adds a visible rectangle to a synthetic editor. Native input,
// the real desktop and a remote model are never used by this fixture.
type cardEditor struct {
	mock.Desktop
	count    atomic.Int32
	freeze   atomic.Bool
	switched atomic.Bool
	posted   chan time.Time
}

func (e *cardEditor) Active(ctx context.Context) (platform.Window, error) {
	w, err := e.Desktop.Active(ctx)
	if e.switched.Load() {
		w.ID = "other-editor"
	}
	return w, err
}

func (e *cardEditor) Execute(ctx context.Context, a platform.Action) error {
	if err := e.Desktop.Execute(ctx, a); err != nil {
		return err
	}
	if !e.freeze.Load() {
		e.count.Add(1)
	}
	select {
	case e.posted <- time.Now():
	default:
	}
	return nil
}
func (e *cardEditor) Capture(ctx context.Context, r platform.Rect) (image.Image, error) {
	img := image.NewRGBA(image.Rect(0, 0, r.Width, r.Height))
	draw.Draw(img, img.Bounds(), image.White, image.Point{}, draw.Src)
	for i := 0; i < int(e.count.Load()); i++ {
		x, y := 10+95*(i%6), 30+120*(i/6)
		draw.Draw(img, image.Rect(x, y, x+72, y+98), image.NewUniform(color.RGBA{35, 112, 212, 255}), image.Point{}, draw.Src)
	}
	return img, ctx.Err()
}
func setupEditor(t *testing.T) (*Desktop, *cardEditor, string) {
	t.Helper()
	base, _ := testDesktop(t, true)
	cfg := base.svc.Config
	cfg.Allow = []string{"mouse_move", "mouse_click", "keyboard_hotkey", "keyboard_press", "keyboard_type"}
	editor := &cardEditor{posted: make(chan time.Time, 32)}
	d, err := Connect(t.Context(), cfg, editor, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	r := d.call(t.Context(), "desktop_observe", raw(object{}), "rapid")
	return d, editor, editorView(t, r)
}

func editorView(t *testing.T, r toolReply) string {
	t.Helper()
	var response struct {
		View struct {
			ID string `json:"view_id"`
		} `json:"view"`
	}
	if len(r.Items) == 0 {
		t.Fatal("empty editor reply")
	}
	if !r.Success || json.Unmarshal([]byte(r.Items[0]["text"].(string)), &response) != nil || response.View.ID == "" {
		t.Fatalf("no fresh editor view: %v", r.Items[0]["text"])
	}
	return response.View.ID
}
func TestFiveVisibleChanges(t *testing.T) {
	d, editor, view := setupEditor(t)
	started := time.Now()
	for i := 0; i < 5; i++ {
		start := time.Now()
		result := d.call(t.Context(), "desktop_act", raw(object{"view_id": view, "steps": []object{{"action": "hotkey", "keys": []string{"CMD", "D"}}}}), "rapid")
		view = editorView(t, result)
		t.Logf("step %d, input through visual verification: %v", i+1, time.Since(start).Round(time.Millisecond))
	}
	if editor.count.Load() != 5 {
		t.Fatal("wrong number of updates")
	}
	t.Logf("five verified steps, local only: %v", time.Since(started).Round(time.Millisecond))
}

func duplicateCards(n int) []object {
	return []object{{"repeat": n, "steps": []object{{"action": "hotkey", "keys": []string{"CMD", "D"}}}}}
}

func editorPlan(t *testing.T, d *Desktop, view string, n int) sequencePlan {
	t.Helper()
	p, ahead, err := d.compileSequence(raw(object{"view_id": view, "batches": duplicateCards(n)}), nil)
	if err != nil || ahead {
		t.Fatalf("plan failed: %v", err)
	}
	return p
}

func TestLocalSequence(t *testing.T) {
	d, e, view := setupEditor(t)
	started := time.Now()
	s := d.runSequence(t.Context(), editorPlan(t, d, view, 5), nil, "desktop", "rapid")
	if !s.result.Success || s.completed != 5 || s.steps != 5 || e.count.Load() != 5 {
		t.Fatalf("failed after %d updates: %v", e.count.Load(), s.result.Items[0]["text"])
	}
	images := 0
	for _, v := range s.result.Items {
		if v["type"] == "inputImage" {
			images++
		}
	}
	if images != 1 || editorView(t, s.result) == view {
		t.Fatal("need exactly one new result image")
	}
	t.Logf("one model call, five verified steps: %v", time.Since(started).Round(time.Millisecond))
}

func TestSequenceLabelsAndNudges(t *testing.T) {
	d, e, view := setupEditor(t)
	names := []string{"Сценарий", "Бронирование", "Оплата", "Подтверждение", "Тесты", "Запуск"}
	p, ahead, err := d.compileSequence(raw(object{"view_id": view, "batches": []object{
		{"steps": []object{{"action": "hotkey", "keys": []string{"SHIFT", "RIGHT"}, "count": 2}}},
		{"texts": names, "steps": []object{{"action": "press", "key": "TAB"}, {"action": "type"}}},
	}}), nil)
	if err != nil || ahead || p.actions != 14 || len(p.batches) != 7 || p.textSize != len(strings.Join(names, "")) {
		t.Fatal("bad expansion", err, p)
	}
	var checked []int
	p.verified = func(n int) { checked = append(checked, n) }
	state := d.runSequence(t.Context(), p, nil, "desktop", "rapid")
	if !state.result.Success || state.completed != 7 || len(checked) != 7 || len(e.Actions) != 14 {
		t.Fatal("unverified sequence", state.completed, checked, len(e.Actions), state.result.Items[0]["text"])
	}
	for i := 0; i < 2; i++ {
		if e.Actions[i].Tool != "keyboard_hotkey" || strings.Join(e.Actions[i].Keys, "+") != "SHIFT+RIGHT" {
			t.Fatal("wrong nudge", e.Actions[i])
		}
	}
	for i, name := range names {
		if e.Actions[2+2*i].Tool != "keyboard_press" || e.Actions[3+2*i].Text != name || checked[i+1] != i+2 {
			t.Fatal("wrong label", i)
		}
	}
}

func TestSequenceRejectsInvalidLastLabelBeforeInput(t *testing.T) {
	d, e, view := setupEditor(t)
	slot := object{"action": "type"}
	for _, batch := range []object{
		{"texts": []string{}, "steps": []object{slot}},
		{"texts": []string{"valid", ""}, "steps": []object{slot}},
		{"texts": []string{"valid", "bad\n"}, "steps": []object{slot}},
		{"texts": []string{"A", "B"}, "repeat": 2, "steps": []object{slot}},
		{"texts": []string{"A", "B"}, "steps": []object{{"action": "type", "text": "surprise"}}},
		{"texts": []string{"A", "B"}, "steps": []object{slot, slot}},
		{"texts": []string{"A", "B"}, "steps": []object{{"action": "press", "key": "TAB"}}},
		{"steps": []object{{"action": "type", "text": "A", "count": 2}}},
		{"steps": []object{{"action": "press", "key": "TAB", "count": 2}}},
		{"steps": []object{{"action": "hotkey", "keys": []string{"CMD", "D"}, "count": 3}}},
		{"steps": []object{{"action": "press", "key": "RIGHT", "count": 0}}},
		{"steps": []object{{"action": "press", "key": "RIGHT", "count": 13}}},
		{"steps": []object{{"action": "press", "key": "RIGHT", "count": 10}}, "repeat": 5},
	} {
		if _, _, err := d.compileSequence(raw(object{"view_id": view, "batches": []object{batch}}), nil); err == nil {
			t.Fatal("unsafe expansion", batch)
		}
	}
	if len(e.Actions) != 0 {
		t.Fatal("input during validation")
	}
}

func TestLocalSequenceValidation(t *testing.T) {
	d, e, view := setupEditor(t)
	for _, batches := range []any{
		duplicateCards(0), duplicateCards(13), duplicateCards(-1),
		[]object{{"steps": []object{{"action": "hotkey", "keys": []string{"CMD", "SHIFT", "K"}}}}},
		[]object{{"steps": []object{{"action": "press", "key": "ENTER"}}}},
		[]object{{"steps": []object{{"action": "click", "x": 14, "y": 56}}}},
		[]object{{"steps": []object{{"action": "type", "text": "line\n"}}}},
		[]object{{"steps": []object{{"action": "type", "text": strings.Repeat("x", 1600)}}, "repeat": 12}},
		[]object{{"steps": []object{{"action": "press", "key": "TAB"}, {"action": "press", "key": "TAB"}, {"action": "press", "key": "TAB"}, {"action": "press", "key": "TAB"}, {"action": "press", "key": "TAB"}}, "repeat": 10}},
	} {
		if _, _, err := d.compileSequence(raw(object{"view_id": view, "batches": batches}), nil); err == nil {
			t.Fatal("accepted invalid sequence")
		}
	}
	prev := &pendingSequence{token: "current", batches: 11}
	if _, _, err := d.compileSequence(raw(object{"after": "current", "batches": duplicateCards(2)}), prev); err == nil {
		t.Fatal("permitted budget reset")
	}
	for _, args := range []object{
		{"after": "current", "plan_next": true},
		{"after": "current", "plan_next": true, "batches": duplicateCards(2)},
		{"after": "current", "plan_next": true, "batches": duplicateCards(1), "view_id": view},
	} {
		if _, _, err := d.compileSequence(raw(args), prev); err == nil {
			t.Fatal("accepted invalid continuation", args)
		}
	}
	for _, s := range []struct{ view, scope string }{{"old", ""}, {view, "foreign"}} {
		if d.runSequence(t.Context(), editorPlan(t, d, s.view, 1), nil, s.scope, "rapid").result.Success {
			t.Fatal("stale or foreign view accepted")
		}
	}
	guide, _ := testDesktop(t, false)
	if _, _, err := guide.compileSequence(raw(object{"view_id": view, "batches": duplicateCards(3)}), nil); err == nil {
		t.Fatal("enabled in guide mode")
	}
	if len(e.posted) > 0 {
		t.Fatal("unexpected input")
	}
}

func TestLocalSequenceStops(t *testing.T) {
	for _, which := range []string{"focus", "frozen", "correction"} {
		t.Run(which, func(t *testing.T) {
			d, e, view := setupEditor(t)
			e.freeze.Store(which == "frozen")
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			current := &turn{ctx: ctx, speed: "rapid"}
			current.startSequence(d, editorPlan(t, d, view, 3), "test")
			current.startSequence(d, editorPlan(t, d, view, 1), "next")
			current.startSequence(d, editorPlan(t, d, view, 1), "last")
			p := current.plan
			next(t, e.posted)
			switch which {
			case "focus":
				e.switched.Store(true)
			case "correction":
				current.hold(d)
			}
			s := d.runSequence(ctx, editorPlan(t, d, view, 2), p, "", "rapid")
			if s.result.Success || len(e.posted) != 0 {
				t.Fatal("continued after", which)
			}
		})
	}
}

func TestSequencePlanning(t *testing.T) {
	d, e, view := setupEditor(t)
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui, commands := make(chan packet, 16), make(chan object, 16), make(chan object, 32), make(chan command, 16)
	l := &link{ctx: ctx, in: in, out: out}
	exit := make(chan error, 1)
	go func() { exit <- interact(ctx, l, "thread", d, commands, func(v object) { ui <- v }) }()
	t.Cleanup(func() { cancel(); next(t, exit) })
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	commands <- command{Type: "submit", Text: "prepare cards", Quick: true, Speed: "rapid"}
	if next(t, out)["method"] != "turn/start" {
		t.Fatal("start")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	call := func(id int, tool string, args object) toolReply {
		t.Helper()
		in <- packet{ID: raw(id), Method: "item/tool/call", Params: raw(object{"threadId": "thread", "turnId": "one", "callId": string(raw(id)), "tool": tool, "arguments": args})}
		return next(t, out)["result"].(toolReply)
	}
	r := call(10, "vision_sequence", object{"view_id": view, "plan_next": true, "batches": duplicateCards(3)})
	if !r.Success || !strings.Contains(r.Items[0]["text"].(string), "after=plan-1") || e.count.Load() >= 3 {
		t.Fatal("planning did not overlap")
	}
	if call(11, "desktop_observe", object{}).Success || call(12, "vision_sequence", object{"after": "wrong"}).Success {
		t.Fatal("pending result bypassed")
	}
	r = call(13, "vision_sequence", object{"after": "plan-1", "plan_next": true, "batches": duplicateCards(1)})
	if !r.Success || !strings.Contains(r.Items[0]["text"].(string), "after=plan-2") || e.count.Load() >= 3 {
		t.Fatal("second plan blocked on first part")
	}
	if call(16, "vision_sequence", object{"after": "plan-1"}).Success ||
		call(17, "vision_sequence", object{"after": "plan-2", "plan_next": true, "batches": duplicateCards(9)}).Success {
		t.Fatal("token reused or batch budget reset")
	}
	r = call(18, "vision_sequence", object{"after": "plan-2", "plan_next": true, "batches": duplicateCards(1)})
	if !r.Success || !strings.Contains(r.Items[0]["text"].(string), "after=plan-3") {
		t.Fatal("third plan rejected")
	}
	r = call(19, "vision_sequence", object{"after": "plan-3"})
	if !r.Success || e.count.Load() != 5 || !r.hasImage() ||
		!strings.Contains(r.Items[len(r.Items)-1]["text"].(string), "Finished 5 batches, 5 steps") {
		t.Fatal("plan did not complete", r.Items[0]["text"])
	}
	checked := 0
	for event := next(t, ui); event["type"] != "tool_end"; event = next(t, ui) {
		if event["type"] == "sequence_progress" {
			checked++
			if event["count"] != checked || event["total"].(int) < checked {
				t.Fatal("bad progress", event)
			}
		}
	}
	if checked < 4 {
		t.Fatal("no progress while running", checked)
	}
	if call(14, "vision_sequence", object{"after": "plan-1", "batches": duplicateCards(1)}).Success {
		t.Fatal("duplicate continuation")
	}
	r = call(15, "vision_sequence", object{"view_id": editorView(t, r), "plan_next": true, "batches": duplicateCards(3)})
	if !r.Success {
		t.Fatal("second plan rejected")
	}
	for range 6 {
		next(t, e.posted)
	}
	commands <- command{Type: "cancel_task"}
	if next(t, out)["method"] != "turn/interrupt" {
		t.Fatal("did not interrupt")
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "interrupted"}})}
	for next(t, ui)["type"] != "stopped" {
	}
	select {
	case <-e.posted:
		t.Fatal("ran input after cancellation")
	case <-time.After(300 * time.Millisecond):
	}
}
