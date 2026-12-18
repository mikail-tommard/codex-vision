package live

import (
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/draw"
	"io"
	"log/slog"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/config"
	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/platform/mock"
)

type synthetic struct {
	mock.Desktop
	changed atomic.Bool
	block   atomic.Bool
	started chan struct{}
}

func (s *synthetic) Capture(ctx context.Context, r platform.Rect) (image.Image, error) {
	if s.block.Load() {
		select {
		case s.started <- struct{}{}:
		default:
		}
		<-ctx.Done()
		return nil, ctx.Err()
	}
	im := image.NewRGBA(image.Rect(0, 0, r.Width, r.Height))
	if s.changed.Load() {
		draw.Draw(im, im.Bounds(), image.NewUniform(color.White), image.Point{}, draw.Src)
	}
	return im, ctx.Err()
}

func testDesktop(t *testing.T, assist bool) (*Desktop, *synthetic) {
	t.Helper()
	cfg := config.Default()
	cfg.StopFile = filepath.Join(t.TempDir(), "stop")
	if assist {
		cfg.Mode = "assist"
		cfg.Allow = []string{"mouse_click", "mouse_move"}
		cfg.AllowedProcesses = []string{"mock.exe"}
		cfg.LocalApproval = true
		cfg.ConfirmEachAction = false
	}
	s := &synthetic{started: make(chan struct{}, 1)}
	d, err := Connect(t.Context(), cfg, s, slog.New(slog.NewJSONHandler(io.Discard, nil)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	return d, s
}
func raw(v any) json.RawMessage { b, _ := json.Marshal(v); return b }

func TestGuideAndAnnotations(t *testing.T) {
	d, s := testDesktop(t, false)
	if d.allowed["desktop_act"] || d.allowed["mouse_drag"] || d.allowed["window_focus"] || d.allowed["workflow_control"] || d.allowed["observation_control"] {
		t.Fatal("mutating tool exposed")
	}
	if d.call(t.Context(), "desktop_act", raw(object{}), "fast").Success {
		t.Fatal("guide posted input")
	}
	result := d.call(t.Context(), "desktop_observe", raw(object{"mode": "continuous", "preview": true}), "fast")
	if !result.Success || len(result.Items) != 2 || result.Items[1]["type"] != "inputImage" {
		t.Fatalf("missing image: %v", result.Items[0])
	}
	if st := d.svc.Observer.Status(); st.Mode != "task" || st.PreviewURL != "" {
		t.Fatal("observation scope")
	}
	if got := d.svc.Observer.Status().CaptureBounds; got != (platform.Rect{Width: 640, Height: 480}) {
		t.Fatal("captured outside window", got)
	}
	var data struct {
		View struct {
			ID string `json:"view_id"`
		} `json:"view"`
	}
	if err := json.Unmarshal([]byte(result.Items[0]["text"].(string)), &data); err != nil || data.View.ID == "" {
		t.Fatal("missing view")
	}
	marks := raw(object{"view_id": data.View.ID, "marks": []mark{{Kind: "pointer", X: 25, Y: 55, Label: "Here"}}})
	a := d.call(t.Context(), "vision_mark", marks, "fast")
	if !a.Success || len(a.Marks) != 1 || a.Marks[0].Y != 55 {
		t.Fatal(a)
	}
	d.svc.Observer.Stop()
	if d.call(t.Context(), "vision_mark", marks, "fast").Success || len(s.Actions) > 0 {
		t.Fatal("stale mark or unexpected input")
	}
}

func TestProjection(t *testing.T) {
	v := mcpserver.LiveView{Width: 800, Height: 500, Bounds: platform.Rect{X: -1600, Y: -220, Width: 1600, Height: 1000}}
	note, err := project(mark{Kind: "note", X: 40, Y: 100, Label: " Цвет ", Detail: " Смените\n   заливку", Color: "green", Side: "above", Size: "large"}, v)
	if err != nil || note.X != -1520 || note.Y != -20 || note.Label != "Цвет" || note.Detail != "Смените заливку" || note.Side != "above" {
		t.Fatal(note, err)
	}
	for _, invalid := range []mark{{Kind: "note", Detail: strings.Repeat("я", 221)}, {Kind: "note", Color: "red"}, {Kind: "note", Side: "elsewhere"}, {Kind: "note", Size: "huge"}} {
		if _, err := project(invalid, v); err == nil {
			t.Fatal("invalid note", invalid)
		}
	}
	arrow, err := project(mark{Kind: "arrow", X: 1, Y: 2, Points: [][]int{{0, 0}, {799, 499}}}, v)
	if err != nil || arrow.Points[0][0] != -1600 || arrow.Points[1][0] != -2 || arrow.Points[1][1] != 778 {
		t.Fatal(arrow, err)
	}
	for _, pts := range [][][]int{nil, {{1}}, {{1, 2, 3}}, {{800, 0}}, {{1, -1}}, make([][]int, 65)} {
		if _, err := project(mark{Kind: "stroke", Points: pts}, v); err == nil {
			t.Fatal("accepted invalid stroke", pts)
		}
	}
	m, err := project(mark{Kind: "box", X: 40, Y: 100, Width: 100, Height: 20}, v)
	if err != nil || m.X != -1520 || m.Y != -20 || m.Width != 200 || m.Height != 40 {
		t.Fatal(m, err)
	}
	for _, mark := range []mark{{Kind: "ring", X: 799, Width: 2, Height: 1}, {Kind: "pointer", Y: 500}, {Kind: "pointer", X: -1}, {Kind: "note", Label: strings.Repeat("x", 81)}, {Kind: "box", Width: 1 << 60, Height: 1}, {Kind: "script"}} {
		if _, err := project(mark, v); err == nil {
			t.Fatalf("accepted %+v", mark)
		}
	}
}

func TestPassiveUpdateDoesNotConsumeMCPDelivery(t *testing.T) {
	d, s := testDesktop(t, false)
	if !d.call(t.Context(), "desktop_observe", raw(object{}), "fast").Success {
		t.Fatal("observe")
	}
	seq := d.svc.Observer.Status().Sequence
	if _, update := d.feed(t.Context(), seq); len(update) != 0 {
		t.Fatal("repeat frame")
	}
	s.changed.Store(true)
	until := time.Now().Add(5 * time.Second)
	for d.svc.Observer.Status().Sequence <= seq && time.Now().Before(until) {
		time.Sleep(50 * time.Millisecond)
	}
	n, input := d.feed(t.Context(), seq)
	if n <= seq || len(input) != 2 || input[1]["type"] != "inputImage" {
		t.Fatal("missing passive update", d.svc.Observer.Status())
	}
	_, frame, err := d.svc.Observer.Next(t.Context(), d.svc.Observer.Status().ID, seq, 0)
	if err != nil || frame == nil {
		t.Fatal("delivery was consumed")
	}
	d.svc.Session.Stop()
	if _, input := d.feed(t.Context(), 0); len(input) != 0 {
		t.Fatal("feed survived stop")
	}
}

func next[T any](t *testing.T, c <-chan T) T {
	t.Helper()
	select {
	case v := <-c:
		return v
	case <-time.After(5 * time.Second):
		t.Fatal("timeout")
		var v T
		return v
	}
}
func TestLiveProtocolAndInterruption(t *testing.T) {
	d, s := testDesktop(t, true)
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui, commands := make(chan packet, 16), make(chan object, 16), make(chan object, 16), make(chan command, 16)
	rpc := &link{ctx: ctx, in: in, out: out}
	exit := make(chan error, 1)
	go func() { exit <- interact(ctx, rpc, "thread", d, commands, func(v object) { ui <- v }) }()
	t.Cleanup(func() { cancel(); next(t, exit) })
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	commands <- command{Type: "submit", Text: "show"}
	if next(t, out)["method"] != "turn/start" {
		t.Fatal("start")
	}
	next(t, ui)
	commands <- command{Type: "submit", Text: "correction"}
	if next(t, ui)["type"] != "steering" {
		t.Fatal("lost early correction")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "turn"}})}
	steer := next(t, out)
	if steer["method"] != "turn/steer" || steer["params"].(object)["expectedTurnId"] != "turn" {
		t.Fatal("bad steer")
	}
	in <- packet{ID: raw(2), Result: raw(object{"turnId": "turn"})}
	call := func(id int, turn, callID, name string) {
		in <- packet{ID: raw(id), Method: "item/tool/call", Params: raw(object{"threadId": "thread", "turnId": turn, "callId": callID, "tool": name, "arguments": object{}})}
	}
	call(10, "foreign", "1", "desktop_act")
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("foreign tool")
	}
	in <- packet{ID: raw(11), Method: "item/commandExecution/requestApproval"}
	if next(t, out)["error"] == nil {
		t.Fatal("unexpected approval")
	}
	s.block.Store(true)
	call(12, "turn", "a", "desktop_observe")
	next(t, s.started)
	call(13, "turn", "a", "desktop_observe")
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("duplicate")
	}
	commands <- command{Type: "takeover"}
	if v := next(t, out); v["method"] != "turn/interrupt" {
		t.Fatal(v)
	}
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("cancelled action succeeded")
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "turn", "status": "interrupted"}})}
	for {
		if event := next(t, ui); event["type"] == "stopped" {
			if event["can_resume"] != true {
				t.Fatal("missing acknowledged interruption")
			}
			break
		}
	}
	call(14, "turn", "b", "desktop_act")
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("late input")
	}
	if d.svc.Observer.Status().State == "running" {
		t.Fatal("still capturing")
	}
	s.block.Store(false)
	commands <- command{Type: "submit", Text: "continue", Resume: true}
	step := next(t, out)
	if step["method"] != "turn/start" {
		t.Fatal("missing continuation")
	}
	input := step["params"].(object)["input"].([]object)
	if len(input) != 3 || input[1]["type"] != "image" || input[2]["text"] != "continue" || len(s.Actions) > 0 {
		t.Fatal("continuation must use fresh evidence without replay")
	}
}

func TestLiveOnlyDeliversFinalReply(t *testing.T) {
	d, _ := testDesktop(t, false)
	ctx, cancel := context.WithCancel(t.Context())
	in, out := make(chan packet, 8), make(chan object, 8)
	ui, commands := make(chan object, 16), make(chan command, 1)
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(e object) { ui <- e })
	}()
	defer func() { cancel(); next(t, exit) }()
	commands <- command{Type: "submit", Text: "What do you see?"}
	if next(t, out)["method"] != "turn/start" {
		t.Fatal("expected turn")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	in <- packet{Method: "item/agentMessage/delta", Params: raw(object{"threadId": "thread", "turnId": "one", "itemId": "draft", "delta": "Looking"})}
	for _, phase := range []string{"commentary", "final_answer"} {
		in <- packet{Method: "item/completed", Params: raw(object{
			"threadId": "thread", "turnId": "one",
			"item": object{"type": "agentMessage", "id": phase, "phase": phase, "text": phase},
		})}
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	answered := false
	for {
		event := next(t, ui)
		switch event["type"] {
		case "delta", "error":
			t.Fatal(event)
		case "answer":
			if answered || event["text"] != "final_answer" {
				t.Fatal(event)
			}
			answered = true
		case "done":
			if !answered {
				t.Fatal("lost final reply")
			}
			return
		}
	}
}

func testThreadParams(t *testing.T, d *Desktop) object {
	t.Helper()
	in, out := make(chan packet, 8), make(chan object, 8)
	l := &link{ctx: t.Context(), in: in, out: out}
	in <- packet{ID: raw(1), Result: raw(object{})}
	in <- packet{ID: raw(2), Result: raw(object{"config": object{"mcp_servers": object{"existing": object{"token": "never-forward"}}}})}
	in <- packet{ID: raw(3), Result: raw(object{"thread": object{"id": "ok"}, "sandbox": object{"type": "readOnly"}})}
	id, err := l.start(t.Context(), t.TempDir(), d)
	if err != nil || id != "ok" {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		next(t, out)
	}
	return next(t, out)["params"].(object)
}

func TestThreadIsolation(t *testing.T) {
	d, _ := testDesktop(t, true)
	params := testThreadParams(t, d)
	if !params["ephemeral"].(bool) || len(params["environments"].([]any)) != 0 || params["config"].(object)["mcp_servers.existing.enabled"] != false || strings.Contains(string(raw(params)), "never-forward") {
		t.Fatal("unexpected thread permissions")
	}
}

func TestCLIQuestionInstructions(t *testing.T) {
	d, _, _ := setupEditor(t)
	params := testThreadParams(t, d)
	prompt := params["developerInstructions"].(string)
	if !strings.Contains(prompt, cliHistoryInstructions) {
		t.Fatal("missing CLI history navigation guidance")
	}
	if !strings.Contains(prompt, cliQuestionInstructions) || strings.Contains(prompt, "file tools or another agent") {
		t.Fatal("an explicit question to the open CLI is still blocked")
	}
	if params["sandbox"] != "read-only" || params["approvalPolicy"] != "never" ||
		params["config"].(object)["mcp_servers.existing.enabled"] != false {
		t.Fatal("asking through the UI must not expand the CLI sandbox")
	}
	for _, tool := range params["dynamicTools"].([]object) {
		switch tool["name"] {
		case "shell", "exec_command", "spawn_agent", "codex", "codex_exec":
			t.Fatal("unexpected execution tool", tool["name"])
		}
	}
	for _, assist := range []bool{false, true} {
		limited, _ := testDesktop(t, assist) // guide or mouse-only
		prompt := testThreadParams(t, limited)["developerInstructions"].(string)
		if strings.Contains(prompt, cliQuestionInstructions) || strings.Contains(prompt, cliHistoryInstructions) {
			t.Fatal("offered keyboard input without keyboard access")
		}
	}
}

// Exercise the two foreground actions in a synthetic editor. No shell, real
// CLI conversation or model is involved. No reply arrives after ENTER.
func TestCLIQuestionUsesFreshDraftView(t *testing.T) {
	for _, switched := range []bool{false, true} {
		d, editor, view := setupEditor(t)
		question := "Как связаны модули проекта?"
		draft := d.panelTool(t.Context(), "desktop_act", raw(object{
			"view_id": view, "steps": []object{{"action": "type", "text": question}}, "wait_ms": 2000,
		}), panelCall{speed: "rapid", quick: true})
		if !draft.hasImage() || len(editor.Actions) != 1 || editor.Actions[0].Text != question {
			t.Fatal("missing draft or unexpected input")
		}
		id := editorView(t, draft)
		if id == view {
			t.Fatal("stale draft view")
		}
		editor.switched.Store(switched)
		enter := raw(object{"view_id": id, "steps": []object{{"action": "press", "key": "ENTER"}},
			"wait_for": "response", "wait_ms": 450, "image_on_timeout": true})
		sent := d.panelTool(t.Context(), "desktop_act", enter, panelCall{speed: "rapid", quick: true})
		if switched {
			if sent.Success || len(editor.Actions) != 1 {
				t.Fatal("sent the question to another window")
			}
			continue
		}
		if !sent.Success || len(editor.Actions) != 2 || editor.Actions[1].Tool != "keyboard_press" ||
			len(editor.Actions[1].Keys) != 1 || editor.Actions[1].Keys[0] != "ENTER" {
			t.Fatal("expected a single submission")
		}
		if d.panelTool(t.Context(), "desktop_act", enter, panelCall{speed: "rapid", quick: true}).Success || len(editor.Actions) != 2 {
			t.Fatal("question submitted again from the consumed view")
		}
	}
}

func TestContinuationRequiresSameForegroundAndCannotBeReplayed(t *testing.T) {
	d, host := streamDesktop(t)
	host.focused.Store(true)
	ctx, cancel := context.WithCancel(t.Context())
	in, out := make(chan packet, 8), make(chan object, 8)
	ui, commands := make(chan object, 16), make(chan command, 4)
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	defer func() { cancel(); next(t, exit) }()
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	resume := command{Type: "submit", Resume: true, Text: "press tab", Quick: true}
	reject := func() {
		t.Helper()
		commands <- resume
		if event := next(t, ui); event["type"] != "error" || len(out) != 0 || len(host.Actions) != 0 {
			t.Fatal("stale continuation", event)
		}
	}
	reject()
	commands <- command{Type: "submit", Text: "describe the window"}
	start := next(t, out)
	in <- packet{ID: raw(start["id"]), Result: raw(object{"turn": object{"id": "task"}})}
	commands <- command{Type: "takeover"}
	if next(t, out)["method"] != "turn/interrupt" {
		t.Fatal("did not interrupt")
	}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "task", "status": "interrupted"}})}
	for {
		e := next(t, ui)
		if e["type"] == "stopped" {
			if e["can_resume"] != true {
				t.Fatal("expected one continuation")
			}
			break
		}
	}
	host.focused.Store(false)
	reject()
	host.focused.Store(true)
	reject()
}
