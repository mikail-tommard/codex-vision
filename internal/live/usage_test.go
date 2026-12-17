package live

import (
	"strings"
	"testing"
	"time"
)

func TestPanelUsage(t *testing.T) {
	l := &link{ctx: t.Context()}
	out := make(chan object, 4)
	l.out = out
	var u usageMonitor
	now := time.Now()
	events := make(chan object, 8)
	emit := func(o object) { events <- o }
	u.poll(l, now, false, emit)
	if len(out) != 0 {
		t.Fatal("read without panel")
	}
	u.poll(l, now, true, emit)
	u.poll(l, now, true, emit)
	req := next(t, out)
	if req["method"] != "account/rateLimits/read" || len(out) != 0 {
		t.Fatal(req)
	}
	w := object{"usedPercent": 0, "windowDurationMins": 300, "resetsAt": 1760000000}
	result := raw(object{"rateLimitsByLimitId": object{"codex": object{"limitId": "codex", "primary": w, "secondary": object{"usedPercent": 40, "windowDurationMins": 10080}, "credits": object{"balance": "PRIVATE"}}}})
	if u.handle(packet{ID: raw(55), Result: result}, emit) || !u.handle(packet{ID: raw(req["id"]), Result: result}, emit) {
		t.Fatal("mismatched reply")
	}
	event := next(t, events)
	windows := event["windows_usage"].([]usageWindow)
	if len(windows) != 2 || *windows[0].Percent != 0 || *windows[1].Percent != 40 || strings.Contains(string(raw(event)), "PRIVATE") {
		t.Fatal("usage fields")
	}
	for _, v := range []object{
		{"limitId": "other", "primary": w},
		{"primary": object{"windowDurationMins": 300}},
		{"primary": object{"usedPercent": -1, "windowDurationMins": 300}},
		{"primary": object{"usedPercent": 101, "windowDurationMins": 300}},
		{"primary": object{"usedPercent": 10, "windowDurationMins": 0}},
	} {
		if usageEvent(raw(object{"rateLimits": v})) != nil {
			t.Fatal(v)
		}
	}
	u.handle(packet{Method: "account/rateLimits/updated", Params: raw(object{"rateLimits": object{"primary": w}})}, emit)
	if next(t, events)["type"] != "usage" {
		t.Fatal("usage notification")
	}
	u.poll(l, now.Add(time.Minute), false, emit)
	next(t, out)
	u.poll(l, now.Add(80*time.Second), false, emit)
	if len(next(t, events)) != 1 || u.request != "" {
		t.Fatal("stale usage")
	}
}

func TestPreferencesStaySeparate(t *testing.T) {
	out := make(chan object, 1)
	l := &link{ctx: t.Context(), out: out}
	turn := &turn{preferences: "Use Mail\n\"example\"", requestText: "Show window"}
	if err := turn.begin(l, "thread", turn.requestText, nil); err != nil {
		t.Fatal(err)
	}
	got := next(t, out)["params"].(object)["input"].([]object)
	if len(got) != 2 || !strings.Contains(got[0]["text"].(string), `"Use Mail\n\"example\""`) || got[1]["text"] != "Show window" {
		t.Fatal(got)
	}
}

func TestEarlyButtonHintsNeverAct(t *testing.T) {
	for _, text := range []string{"нажми кнопку Пауза", "click button Save", "наведи курсор на кнопку Пауза", "покажи кнопку Готово"} {
		if q := speechHint(text); q.kind != "hint" || q.label == "" {
			t.Fatal(text, q)
		}
	}
	if q := speechHint("Обведи кнопку Поиск"); q != (shortcut{kind: "ring", label: "поиск"}) {
		t.Fatal(q)
	}
	for _, text := range []string{"найди надпись Вход", "scroll up", "press tab", "нажми кнопку Пауза и отправь", "не нажми кнопку Готово", "покажи папку docs"} {
		if q := speechHint(text); q.kind != "" {
			t.Fatal(text, q)
		}
	}
}
