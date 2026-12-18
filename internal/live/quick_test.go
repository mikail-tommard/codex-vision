package live

import (
	"context"
	"strings"
	"testing"
	"time"

	"example.com/codex-vision/internal/platform"
)

func TestLocalGrammar(t *testing.T) {
	for _, test := range []struct {
		text           string
		assist, review bool
		kind, label    string
	}{
		{"покажи центр окна", false, false, "center", ""},
		{"Где кнопка «Поиск»?", false, false, "hint", "поиск"},
		{"Покажи надпись «Экспорт»", false, false, "text", "экспорт"},
		{"Покажи папку docs", false, false, "text", "docs"},
		{"Где папка док с?", false, false, "text", "docs"},
		{"Покажи папку дог с", true, false, "text", "docs"},
		{"Покажи надпись докс", false, false, "text", "docs"},
		{"Покажи папку docs в VS Code", true, false, "", ""},
		{"Покажи папку ~/docs", true, false, "", ""},
		{"Нажми папку док с", true, false, "", ""},
		{"найди надпись Печать и нажми кнопку", true, false, "", ""},
		{"ПРОКРУТИ ВНИЗ.", true, false, "down", ""},
		{"прокрути вверх", false, false, "", ""},
		{"scroll down and send", true, true, "", ""},
		{"не нажми кнопку Play", true, true, "", ""},
		{"press tab?", true, true, "", ""},
		{"наведи курсор на кнопку Пауза", true, false, "point", "пауза"},
		{"нажми кнопку «Отправить»", true, false, "", ""},
		{"нажми кнопку Play", true, false, "click", "play"},
		{"нажми кнопку Настройки", true, true, "click", "настройки"},
		{"нажми кнопку Назад и открой окно", true, true, "", ""},
		{"нажми кнопку Выход", false, true, "", ""},
		{"click button \"\"", true, true, "", ""},
		{"click button Play\nnow", true, false, "", ""},
	} {
		got := parseShortcut(test.text, test.assist, test.review)
		if got.kind != test.kind || got.label != test.label {
			t.Errorf("%q => %#v", test.text, got)
		}
	}
}
func TestNavigationGrammar(t *testing.T) {
	for _, row := range []struct {
		text string
		want shortcut
	}{
		{"прокрути вниз два раза", shortcut{kind: "down", repeat: 2}},
		{"Прокрути три раза вверх.", shortcut{kind: "up", repeat: 3}},
		{"нажми таб дважды", shortcut{kind: "TAB", repeat: 2}},
		{"нажми Tab 4 раза", shortcut{kind: "TAB", repeat: 4}},
		{"нажми клавишу табуляции три раза", shortcut{kind: "TAB", repeat: 3}},
		{"прокрути страницу вниз два раза", shortcut{kind: "down", repeat: 2}},
		{"пролистать вниз два раза", shortcut{kind: "down", repeat: 2}},
		{"на страницу вниз пять раз", shortcut{kind: "PAGEDOWN", repeat: 5}},
		{"press tab twice", shortcut{kind: "TAB", repeat: 2}},
	} {
		if got := parseShortcut(row.text, true, true); got != row.want {
			t.Errorf("%s => %#v", row.text, got)
		}
		if parseShortcut(row.text, false, true).kind != "" || speechHint(row.text).kind != "" {
			t.Errorf("navigation in guide or preview: %s", row.text)
		}
	}
	for _, text := range []string{"не нажми таб два раза", "прокрути вниз два раза и нажми", "нажми таб три раза?",
		"прокрути вниз шесть раз", "прокрути три раза вниз два раза", "нажми enter дважды", "напечатай нажми таб дважды",
		"про груди вниз два раза", "нажми так два раза", "нажми кнопку Пауза два раза", "обведи кнопку дубль два раза"} {
		if q := parseShortcut(text, true, true); q.repeat != 0 {
			t.Errorf("unexpected repeated input: %s", text)
		}
	}
}

func TestLocalNavigation(t *testing.T) {
	base, _ := testDesktop(t, true)
	for _, mode := range []string{"scroll", "tab", "focus", "cancel", "limit", "missing"} {
		t.Run(mode, func(t *testing.T) {
			cfg := base.svc.Config
			cfg.Images = false
			cfg.Allow = []string{"mouse_scroll", "keyboard_press"}
			if mode == "limit" {
				cfg.MaxPerTask = 1
			}
			if mode == "missing" {
				cfg.Allow = []string{"mouse_move"}
			}
			e := &cardEditor{posted: make(chan time.Time, 6)}
			d, err := Connect(t.Context(), cfg, e, base.svc.Log)
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			text := "прокрути вниз три раза"
			if mode == "tab" {
				text = "нажми таб три раза"
			}
			result := make(chan toolReply, 1)
			go func() { result <- d.quick(ctx, parseShortcut(text, true, false), "rapid") }()
			if mode == "focus" || mode == "cancel" {
				next(t, e.posted)
				if mode == "focus" {
					e.switched.Store(true)
				} else {
					cancel()
				}
			}
			r := next(t, result)
			want := 1
			if mode == "scroll" || mode == "tab" {
				want = 3
			} else if mode == "missing" {
				want = 0
			}
			if r.Success != (want == 3) || len(e.Actions) != want || d.svc.Observer.Status().ID != "" {
				t.Fatalf("got %d actions, success=%v", len(e.Actions), r.Success)
			}
			for _, action := range e.Actions {
				if mode == "tab" && (action.Tool != "keyboard_press" || len(action.Keys) != 1 || action.Keys[0] != "TAB") ||
					mode != "tab" && (action.Tool != "mouse_scroll" || action.Delta != -360) {
					t.Fatal("wrong navigation event", action.Tool)
				}
			}
			if d.svc.LiveNavigation(ctx, "click", "rapid", 2) == nil || d.svc.LiveNavigation(ctx, "up", "rapid", 6) == nil {
				t.Fatal("unbounded input")
			}
		})
	}
}

type terminalNavigationDesk struct {
	cardEditor
	process string
}

func (d *terminalNavigationDesk) Active(ctx context.Context) (platform.Window, error) {
	w, err := d.cardEditor.Active(ctx)
	w.Process, w.Title = d.process, "Terminal — codex"
	return w, err
}

func TestExistingScrollInTerminal(t *testing.T) {
	base, _ := testDesktop(t, true)
	const terminal = "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
	for _, mode := range []string{"up", "down", "other_app", "mouse_only", "no_scroll_grant", "no_process_grant", "focus_change"} {
		t.Run(mode, func(t *testing.T) {
			cfg := base.svc.Config
			cfg.Images = false
			cfg.Allow = []string{"mouse_scroll", "keyboard_press"}
			cfg.AllowedProcesses = []string{terminal, "other.exe"}
			desk := &terminalNavigationDesk{process: terminal}
			desk.posted = make(chan time.Time, 3)
			if mode == "other_app" {
				desk.process = "other.exe"
			}
			if mode == "mouse_only" {
				cfg.Allow = []string{"mouse_scroll"}
			}
			if mode == "no_scroll_grant" {
				cfg.Allow = []string{"keyboard_press"}
			}
			if mode == "no_process_grant" {
				cfg.AllowedProcesses = []string{"other.exe"}
			}
			d, err := Connect(t.Context(), cfg, desk, base.svc.Log)
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			text := "Прокрути вверх"
			if mode == "down" {
				text = "прокрути вниз два раза"
			} else if mode == "focus_change" {
				text = "прокрути вверх три раза"
			}
			done := make(chan toolReply, 1)
			go func() { done <- d.quick(t.Context(), parseShortcut(text, true, false), "rapid") }()
			if mode == "focus_change" {
				next(t, desk.posted)
				desk.switched.Store(true)
			}
			result := next(t, done)
			if mode == "no_scroll_grant" || mode == "no_process_grant" {
				if result.Success || len(desk.Actions) != 0 {
					t.Fatal("sent input without the required grants")
				}
				return
			}
			want := 1
			if mode == "down" {
				want = 2
			}
			if result.Success != (mode != "focus_change") || len(desk.Actions) != want {
				t.Fatal(mode, result.Success, len(desk.Actions))
			}
			for _, a := range desk.Actions {
				if mode == "other_app" || mode == "mouse_only" {
					if a.Tool != "mouse_scroll" || a.Delta != 360 {
						t.Fatal("wheel behavior changed outside the allowed terminal")
					}
				} else if a.Tool != "keyboard_press" || a.WindowID != "mock-window" || len(a.Keys) != 1 ||
					(mode == "down" && a.Keys[0] != "PAGEDOWN") || (mode != "down" && a.Keys[0] != "PAGEUP") {
					t.Fatal("unexpected input in Terminal", a.Tool, a.Keys)
				}
			}
		})
	}
}

func TestLocalAndPrefetch(t *testing.T) {
	d, s := testDesktop(t, false)
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui, commands := make(chan packet, 32), make(chan object, 32), make(chan object, 32), make(chan command, 32)
	rpc := &link{ctx: ctx, in: in, out: out}
	exit := make(chan error, 1)
	go func() { exit <- interact(ctx, rpc, "thread", d, commands, func(v object) { ui <- v }) }()
	t.Cleanup(func() { cancel(); next(t, exit) })
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	commands <- command{Type: "submit", Text: "покажи центр окна", Quick: true, Feed: true}
	var marked bool
	for {
		event := next(t, ui)
		if event["type"] == "marks" {
			m := event["marks"].([]mark)[0]
			marked = m.X == 320 && m.Y == 240
		}
		if event["type"] == "done" {
			break
		}
	}
	if !marked || len(out) > 0 || d.svc.Observer.Status().ID != "" {
		t.Fatal("local command touched model or capture")
	}
	commands <- command{Type: "submit", Text: "describe the current view", Quick: true, Feed: true}
	packetOut := next(t, out)
	params := packetOut["params"].(object)
	items := params["input"].([]object)
	if len(items) != 3 || items[1]["type"] != "image" || !strings.Contains(items[0]["text"].(string), "width=640 height=480") ||
		strings.Contains(items[0]["text"].(string), "Synthetic test window") || items[2]["text"] != "describe the current view" {
		t.Fatal("unsafe or missing initial image")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "turn"}})}
	commands <- command{Type: "hold"}
	for next(t, ui)["type"] != "held" {
	}
	if d.svc.Observer.Status().State == "running" {
		t.Fatal("held capture")
	}
	in <- packet{ID: raw(43), Method: "item/tool/call", Params: raw(object{"threadId": "thread", "turnId": "turn", "callId": "1", "tool": "desktop_observe", "arguments": object{}})}
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("held tool")
	}
	commands <- command{Type: "submit", Text: "change it"}
	if next(t, out)["method"] != "turn/steer" {
		t.Fatal("correction not sent")
	}
	in <- packet{ID: raw(2), Result: raw(object{"turnId": "turn"})}
	in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "turn", "status": "completed"}})}
	for next(t, ui)["type"] != "done" {
	}
	s.block.Store(true)
	commands <- command{Type: "submit", Text: "test cancel", Feed: true}
	next(t, s.started)
	commands <- command{Type: "stop"}
	for next(t, ui)["type"] != "stopped" {
	}
	if len(out) > 0 {
		t.Fatal("cancelled initial screenshot reached Codex")
	}
}

func TestColdLocalCommandAndCancellation(t *testing.T) {
	d, _ := testDesktop(t, false)
	ctx, cancel := context.WithCancel(t.Context())
	opening := make(chan connection, 1)
	in, out := make(chan packet, 8), make(chan object, 8)
	ui, commands := make(chan object, 16), make(chan command, 16)
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, opening: opening}, "", d, commands, func(v object) { ui <- v })
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
	if next(t, ui)["type"] != "local_ready" {
		t.Fatal("local readiness must be independent of Codex")
	}
	commands <- command{Type: "submit", Text: "покажи центр окна", Feed: true, Quick: true, Model: "unavailable"}
	for _, kind := range []string{"working", "tool", "marks", "tool_end", "done"} {
		if got := next(t, ui)["type"]; got != kind {
			t.Fatalf("want %s, got %s", kind, got)
		}
	}
	commands <- command{Type: "submit", Text: "first request", Feed: true}
	commands <- command{Type: "stop"}
	for next(t, ui)["type"] != "stopped" {
	}
	commands <- command{Type: "submit", Text: "second request"}
	commands <- command{Type: "hold"}
	for next(t, ui)["type"] != "held" {
	}
	opening <- connection{link: &link{ctx: ctx, in: in, out: out}, thread: "real"}
	if next(t, ui)["type"] != "ready" || len(out) != 0 || d.svc.Observer.Status().ID != "" {
		t.Fatal("cancelled or held request leaked")
	}
	commands <- command{Type: "submit", Text: "correction"}
	p := next(t, out)
	items := p["params"].(object)["input"].([]object)
	if p["method"] != "turn/start" || len(items) != 1 || items[0]["text"] != "second request\ncorrection" {
		t.Fatal("correction lost during startup")
	}
}

func TestSpeechPreviewCanOnlyPoint(t *testing.T) {
	d, s := testDesktop(t, true)
	ctx, cancel := context.WithCancel(t.Context())
	in, out := make(chan packet, 8), make(chan object, 8)
	ui, commands := make(chan object, 16), make(chan command, 16)
	exit := make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
	next(t, ui)
	for i, text := range []string{"прокрути вверх", "нажми кнопку Play", "найди надпись Импорт", "покажи центр окна"} {
		commands <- command{Type: "preview", Preview: uint64(i + 1), Text: text, Feed: true, Quick: true}
	}
	v := next(t, ui)
	if v["type"] != "preview" || v["preview_id"] != uint64(4) || v["marks"].([]mark)[0].X != 320 {
		t.Fatal(v)
	}
	if len(out) > 0 || len(s.Actions) != 0 || d.svc.Observer.Status().ID != "" {
		t.Fatal("partial speech reached Codex, posted input or started capture")
	}
}

type textFixture struct {
	*synthetic
	calls int
}

func (s *textFixture) LocateText(ctx context.Context, bounds platform.Rect, text string) (platform.Rect, error) {
	s.calls++
	if text == "export" && bounds == (platform.Rect{Width: 640, Height: 480}) {
		return platform.Rect{X: 45, Y: 40, Width: 70, Height: 24}, ctx.Err()
	}
	return platform.Rect{X: 641, Width: 70, Height: 24}, nil
}

func TestLocalTextSearchScope(t *testing.T) {
	d, s := testDesktop(t, false)
	f := &textFixture{synthetic: s}
	for _, enabled := range []bool{false, true} {
		cfg := d.svc.Config
		cfg.Images = enabled
		desk, err := Connect(t.Context(), cfg, f, d.svc.Log)
		if err != nil {
			t.Fatal(err)
		}
		defer desk.Close()
		result := desk.quick(t.Context(), parseShortcut("find text Export", false, false), "rapid")
		if !enabled && (result.Success || f.calls != 0) {
			t.Fatal("images disabled but text reader called")
		}
		if enabled && (!result.Success || len(result.Marks) != 1 || result.Marks[0].X != 45 || f.calls != 1) {
			t.Fatal("scoped local highlight failed")
		}
		if desk.quick(t.Context(), shortcut{kind: "text", label: "outside"}, "rapid").Success {
			t.Fatal("target outside window")
		}
		if len(s.Actions) != 0 || desk.svc.Observer.Status().ID != "" {
			t.Fatal("text search posted input or started a stream")
		}
	}
}

type buttons struct {
	*synthetic
	count       int
	unavailable bool
	reads       int
	changed     string
}

func (d *buttons) ReadUIContext(ctx context.Context, w platform.Window) (platform.UIContext, error) {
	if d.changed == "document" {
		return platform.UIContext{ID: "doc2", Kind: "window"}, ctx.Err()
	}
	return platform.UIContext{ID: "doc1", Kind: "window"}, ctx.Err()
}

func (d *buttons) Active(ctx context.Context) (platform.Window, error) {
	w, err := d.synthetic.Active(ctx)
	if d.changed == "window" {
		w.ID = "another"
	}
	return w, err
}
func (d *buttons) ReadControls(ctx context.Context, w platform.Window, n int) (platform.ControlSnapshot, error) {
	d.reads++
	c, _ := d.ReadUIContext(ctx, w)
	raw := platform.ControlSnapshot{Context: &c, Truncated: d.unavailable}
	enabled := true
	for range d.count {
		raw.Controls = append(raw.Controls, platform.UIControl{Identity: "button", Role: "AXButton", Label: "Play", Bounds: platform.Rect{X: 10, Y: 20, Width: 100, Height: 30}, Enabled: &enabled})
	}
	switch d.changed {
	case "identity":
		raw.Controls[0].Identity = "new"
	case "moved":
		raw.Controls[0].Bounds.X++
	case "disabled":
		enabled = false
	case "ambiguous":
		copy := raw.Controls[0]
		copy.Label, copy.Identity = "PLAY", "other"
		raw.Controls = append(raw.Controls, copy)
	}
	return raw, ctx.Err()
}

func TestSpeechTargetReusedOnlyWithFreshFinalEvidence(t *testing.T) {
	for _, mode := range []string{"same", "new_phrase", "window", "document", "identity", "moved", "disabled", "ambiguous", "expired"} {
		t.Run(mode, func(t *testing.T) {
			base, desk := testDesktop(t, true)
			app := &buttons{synthetic: desk, count: 1}
			d, err := Connect(t.Context(), base.svc.Config, app, base.svc.Log)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(d.Close)
			p := dialogue(t, d)
			c := command{Type: "preview", Text: "нажми кнопку Play", Preview: 32, Quick: true, Speed: "rapid"}
			p.commands <- c
			p.wait(t, "preview")
			if app.reads != 1 || len(app.Actions) != 0 || len(p.out) != 0 || d.svc.Observer.Status().ID != "" {
				t.Fatal("partial speech did more than discover one control")
			}
			app.changed = mode
			if mode == "new_phrase" {
				c.Text = "Покажи центр окна"
			}
			if mode == "expired" {
				p.ticks <- time.Now().Add(2 * time.Second)
			}
			c.Type = "submit"
			p.commands <- c
			switch mode {
			case "same", "expired":
				p.wait(t, "done")
				reads := 2
				if mode == "expired" {
					reads = 3
				}
				if app.reads != reads || len(app.Actions) != 1 || app.Actions[0].Tool != "mouse_click" {
					t.Fatal("missing separate pre-input validation or duplicate discovery", app.reads, len(app.Actions))
				}
			case "new_phrase":
				p.wait(t, "done")
				if len(app.Actions) != 0 {
					t.Fatal("draft overrode final words")
				}
			default:
				p.wait(t, "error")
				if len(app.Actions) != 0 {
					t.Fatal("stale speech target used")
				}
			}
			if len(p.out) != 0 {
				t.Fatal("local command reached model")
			}
		})
	}
}

func TestSpeechWindowPreparationBoundToFinalPhrase(t *testing.T) {
	d, s := testDesktop(t, false)
	c := command{Type: "preview", Text: "Какие окна открыты?", Preview: 12, WindowPreview: true, Quick: true}
	p, ok := d.prepareSpeech(t.Context(), c)
	if !ok || len(p.windows) == 0 || len(p.marks) != 0 || len(s.Actions) > 0 || d.svc.Observer.Status().ID != "" {
		t.Fatal("window preparation should only read local inventory")
	}
	c.Type = "windows"
	now := time.Now()
	if !p.matches(c, now) || p.matches(c, p.until) {
		t.Fatal("wrong TTL")
	}
	for _, mode := range []string{"id", "words", "scope", "quick", "resume", "other"} {
		changed := c
		switch mode {
		case "id":
			changed.Preview++
		case "words":
			changed.Text += "!"
		case "scope":
			changed.Scope = "desktop"
		case "quick":
			changed.Quick = false
		case "resume":
			changed.Resume = true
		case "other":
			changed.Type = "live_start"
		}
		if p.matches(changed, now) {
			t.Fatal("draft escaped scope", mode)
		}
	}
}
func TestQuickTargetRequiresEvidence(t *testing.T) {
	d, s := testDesktop(t, true)
	app := &buttons{synthetic: s, count: 1}
	// Reconnect with a control reader present at construction, before any calls.
	real, err := Connect(t.Context(), d.svc.Config, app, d.svc.Log)
	if err != nil {
		t.Fatal(err)
	}
	defer real.Close()
	for _, sample := range []struct{ text, shape string }{
		{"click button Play", "box"}, {"обведи кнопку Play", "ring"},
		{"покажи стрелкой на кнопку Play", "arrow"}, {"подчеркни кнопку Play", "stroke"},
	} {
		hint := real.quick(t.Context(), speechHint(sample.text), "rapid")
		if !hint.Success || len(hint.Marks) != 1 || hint.Marks[0].Kind != sample.shape || len(s.Actions) != 0 || real.svc.Observer.Status().ID != "" {
			t.Fatal("expected local highlight without input", sample)
		}
		if sample.shape == "arrow" && (hint.Marks[0].Points[0][0] != 60 || hint.Marks[0].Points[0][1] != 35) {
			t.Fatal("arrow tip")
		}
		if sample.shape == "stroke" && (hint.Marks[0].Y != 49 || hint.Marks[0].Points[0][0] != 109) {
			t.Fatal("underline")
		}
	}
	action := parseShortcut("click button Play", true, false)
	app.count = 2
	if real.quick(t.Context(), action, "rapid").Success {
		t.Fatal("ambiguous target")
	}
	app.count = 1
	app.unavailable = true
	if real.quick(t.Context(), action, "rapid").Success {
		t.Fatal("truncated tree")
	}
	app.unavailable = false
	if !real.quick(t.Context(), action, "rapid").Success {
		t.Fatal("confirmed target")
	}
	if len(s.Actions) != 1 || s.Actions[0].Tool != "mouse_click" || s.Actions[0].X != 60 || s.Actions[0].Y != 35 {
		t.Fatal("wrong actions", s.Actions)
	}
	real.svc.Session.Stop()
	if real.quick(t.Context(), action, "rapid").Success || len(s.Actions) != 1 {
		t.Fatal("stop ignored")
	}
}
