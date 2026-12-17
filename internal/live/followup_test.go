package live

import (
	"context"
	"image"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

// Use the panel protocol, including the time before turn/start is acknowledged.
type panelFixture struct {
	in       chan packet
	out, ui  chan object
	commands chan command
}

func runPanel(t *testing.T, d *Desktop) *panelFixture {
	t.Helper()
	p := &panelFixture{make(chan packet, 16), make(chan object, 16), make(chan object, 64), make(chan command, 16)}
	ctx, cancel := context.WithCancel(t.Context())
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: p.in, out: p.out}, "thread", d, p.commands, func(e object) { p.ui <- e })
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
	p.wait(t, "ready")
	return p
}

func (p *panelFixture) wait(t *testing.T, kind string) {
	t.Helper()
	for {
		e := next(t, p.ui)
		if e["type"] == kind {
			return
		}
		switch e["type"] {
		case "stopped", "error", "warning", "fatal":
			t.Fatalf("waiting for %s, got %v", kind, e)
		}
	}
}

func (p *panelFixture) input(t *testing.T, method string) []object {
	t.Helper()
	req := next(t, p.out)
	if req["method"] != method {
		t.Fatalf("want %s, got %v", method, req["method"])
	}
	return req["params"].(object)["input"].([]object)
}

func TestGuideRechecksRestoredFocusOnNextRequest(t *testing.T) {
	base, screen := testDesktop(t, false)
	f := &streamDesk{separateWindows: &separateWindows{synthetic: screen}}
	d, err := Connect(t.Context(), base.svc.Config, f, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	p := runPanel(t, d)
	question := command{Type: "submit", Text: "Что на экране?", Quick: true}
	for range 2 {
		p.commands <- question
		p.wait(t, "warning")
		p.wait(t, "done")
		if len(p.out) != 0 {
			t.Fatal("sent a blind request without focus")
		}
	}
	f.focused.Store(true)
	if d.call(t.Context(), "desktop_observe", raw(object{}), "rapid").Success {
		t.Fatal("a tool call alone must not unblock focus")
	}
	p.commands <- question
	input := p.input(t, "turn/start")
	if len(input) != 3 || input[1]["type"] != "image" || len(screen.Actions) != 0 {
		t.Fatal("guide remained blind after the user restored focus")
	}
}

func TestLiveCorrectionRefreshesScreen(t *testing.T) {
	d, f := streamDesktop(t)
	p := runPanel(t, d)
	p.commands <- command{Type: "live_start", Scope: "desktop"}
	p.wait(t, "live_ready")
	c := command{Type: "submit", Scope: "desktop", Live: true, Text: "посмотри"}
	p.commands <- c
	before := p.input(t, "turn/start")
	p.commands <- command{Type: "hold"}
	p.wait(t, "held")
	f.source.white.Store(true)
	f.source.revision.Store(3)
	if f.source.copies.Load() != 1 {
		t.Fatal("unfinished speech must not request a frame")
	}
	c.Text = "а сейчас?"
	p.commands <- c
	p.wait(t, "steering")
	p.in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "turn"}})}
	after := p.input(t, "turn/steer")
	if len(after) != 3 || after[2]["text"] != c.Text || after[1]["type"] != "image" ||
		before[1]["url"] == after[1]["url"] || !strings.Contains(after[0]["text"].(string), `"stream_frame":3`) {
		t.Fatal("correction did not carry the new live image")
	}
}

func TestCorrectionDuringFirstCapture(t *testing.T) {
	d, screen := testDesktop(t, false)
	p := runPanel(t, d)
	screen.block.Store(true)
	p.commands <- command{Type: "submit", Text: "посмотри", Feed: true}
	next(t, screen.started)
	screen.block.Store(false)
	p.commands <- command{Type: "submit", Text: "вот здесь", Feed: true}
	input := p.input(t, "turn/start")
	if len(input) != 3 || input[1]["type"] != "image" || input[2]["text"] != "посмотри\nвот здесь" {
		t.Fatal("correction discarded the first image or request")
	}
}

func TestTwoVisualRequestsUseNewForegroundImages(t *testing.T) {
	d, screen := testDesktop(t, false)
	p := runPanel(t, d)
	p.commands <- command{Type: "submit", Text: "Что на экране?", Quick: true}
	first := p.input(t, "turn/start")
	if len(first) != 3 || first[1]["type"] != "image" {
		t.Fatal("explicit screen question made a text-only request")
	}
	p.in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	p.wait(t, "done")
	if d.svc.Observer.Status().State == "running" {
		t.Fatal("one-shot observation remained active")
	}
	screen.changed.Store(true)
	p.commands <- command{Type: "preview", Text: "а сейчас", Preview: 2}
	p.commands <- command{Type: "submit", Text: "А сейчас?", Quick: true}
	second := p.input(t, "turn/start")
	if len(second) != 3 || second[1]["type"] != "image" || first[1]["url"] == second[1]["url"] ||
		!strings.Contains(second[0]["text"].(string), "width=640 height=480") || len(screen.Actions) != 0 {
		t.Fatal("second request lost the new foreground image")
	}
}

type changingForeground struct {
	*synthetic
	switched atomic.Bool
	reads    atomic.Int32
}

func (d *changingForeground) Active(ctx context.Context) (platform.Window, error) {
	w, err := d.synthetic.Active(ctx)
	if d.switched.Load() {
		w.ID = "different-window"
	}
	return w, err
}

func (d *changingForeground) Capture(ctx context.Context, b platform.Rect) (image.Image, error) {
	d.reads.Add(1)
	return d.synthetic.Capture(ctx, b)
}

func TestShortFollowUpCannotCaptureAnotherWindow(t *testing.T) {
	base, screen := testDesktop(t, false)
	f := &changingForeground{synthetic: screen}
	d, err := Connect(t.Context(), base.svc.Config, f, base.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	p := runPanel(t, d)
	p.commands <- command{Type: "submit", Text: "Что на экране?", Quick: true}
	p.input(t, "turn/start")
	p.in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	p.wait(t, "done")
	before := f.reads.Load()
	f.switched.Store(true)
	p.commands <- command{Type: "submit", Text: "А теперь?", Quick: true}
	p.wait(t, "warning")
	p.wait(t, "done")
	if f.reads.Load() != before || len(p.out) != 0 {
		t.Fatal("a short follow-up leaked a different window")
	}
	p.commands <- command{Type: "submit", Text: "А теперь?", Quick: true}
	if items := p.input(t, "turn/start"); len(items) != 1 || f.reads.Load() != before {
		t.Fatal("failed follow-up left a capture pending")
	}
}

func TestShortFollowUpExpires(t *testing.T) {
	now := time.Now()
	last := recentQuestion{window: "one", until: now.Add(30 * time.Second)}
	c := command{Quick: true, Text: "А сейчас?"}
	if last.followUp(c, now) != "one" || last.followUp(c, last.until) != "" {
		t.Fatal("unexpected follow-up lifetime")
	}
	for _, invalid := range []command{
		{Text: "А сейчас?"}, {Quick: true, Text: "А сейчас?", Scope: "two"},
		{Quick: true, Text: "А сейчас? Отправь"}, {Quick: true, Text: "А сейчас?", Feed: true},
	} {
		if last.followUp(invalid, now) != "" {
			t.Fatal("unexpected implicit screen request")
		}
	}
}

func TestOneShotRequiresExplicitVisualRequest(t *testing.T) {
	for _, text := range []string{"Опиши, что сейчас видно в окне. Ответь одной фразой.",
		"что ты видишь на моём экране?", "Кратко опиши что у меня открыто в активном окне", "Describe the active window"} {
		if !asksToSeeWindow(text) {
			t.Errorf("missing explicit request %q", text)
		}
	}
	for _, text := range []string{"а сейчас?", "не смотри на экран", "набери что на экране",
		"скажи «что на экране»", "что на экране и нажми Enter", "what's on my screen tomorrow",
		"опиши, что на экране. Не делай снимок", "что на экране\nне нужно", "что видно в окне браузера"} {
		task := &turn{pending: text, quick: true}
		if task.wantsFrame(true) {
			t.Errorf("unexpected automatic capture for %q", text)
		}
	}
	task := &turn{pending: "что на экране"}
	if task.wantsFrame(true) {
		t.Error("disabled quick commands captured the foreground")
	}
	task.quick = true
	if task.wantsFrame(false) || !task.wantsFrame(true) || task.frameForResult() != nil {
		t.Error("single image ignored image settings or enabled passive frames")
	}
	task.buffered = "не нужно"
	if task.wantsFrame(true) {
		t.Error("obsolete request authorized a new image")
	}
	task.feed = true
	task.frames = 12
	if task.wantsFrame(true) {
		t.Error("correction exceeded the automatic frame cap")
	}
}

func TestStopDuringCorrectionCancelsCapture(t *testing.T) {
	d, screen := testDesktop(t, false)
	p := runPanel(t, d)
	c := command{Type: "submit", Text: "первый вопрос", Feed: true}
	p.commands <- c
	p.input(t, "turn/start")
	p.in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	screen.block.Store(true)
	c.Text = "уточнение"
	p.commands <- c
	next(t, screen.started)
	p.commands <- command{Type: "stop"}
	if req := next(t, p.out); req["method"] != "turn/interrupt" {
		t.Fatal("a pending frame delayed cancellation")
	}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "interrupted"}})}
	p.wait(t, "stopped")
	if len(p.out) != 0 || d.svc.Observer.Status().State == "running" {
		t.Fatal("an image escaped a stopped task")
	}
}
