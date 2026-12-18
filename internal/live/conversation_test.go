package live

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

// A controlled clock and an independent incoming pipe per app-server.
// Unbuffered sends let a tick follow a specific notification deterministically.
type dialoguePanel struct {
	*panelFixture
	ctx     context.Context
	ticks   chan time.Time
	opening chan connection
	exit    chan error
}

func dialogue(t *testing.T, d *Desktop) *dialoguePanel {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	p := &dialoguePanel{
		panelFixture: &panelFixture{make(chan packet), make(chan object, 16), make(chan object, 64), make(chan command)},
		ctx:          ctx,
		ticks:        make(chan time.Time),
		opening:      make(chan connection, 1),
		exit:         make(chan error, 1),
	}
	rpc := &link{ctx: ctx, in: p.in, out: p.out, reopen: func() <-chan connection { return p.opening }}
	go func() {
		defer close(p.exit)
		p.exit <- interactOnTicks(ctx, rpc, "thread", d, p.commands, func(e object) { p.ui <- e }, p.ticks)
	}()
	t.Cleanup(func() { cancel(); next(t, p.exit) })
	p.wait(t, "ready")
	return p
}

func (p *dialoguePanel) connect(t *testing.T, thread string) {
	t.Helper()
	p.wait(t, "refreshing")
	p.in = make(chan packet)
	p.opening <- connection{link: &link{ctx: p.ctx, in: p.in, out: p.out}, thread: thread}
	p.wait(t, "ready")
}

func (p *dialoguePanel) accept(t *testing.T, thread, id string) []object {
	t.Helper()
	r := next(t, p.out)
	if r["method"] != "turn/start" {
		t.Fatalf("unexpected request %v", r["method"])
	}
	params := r["params"].(object)
	if params["threadId"] != thread || params["serviceTierForTurn"] != "default" {
		t.Fatalf("unexpected thread or tier %v / %v", params["threadId"], params["serviceTierForTurn"])
	}
	p.in <- packet{ID: raw(r["id"]), Result: raw(object{"turn": object{"id": id}})}
	return params["input"].([]object)
}

func (p *dialoguePanel) complete(thread, id, answer string, tokens int) {
	p.in <- packet{Method: "thread/tokenUsage/updated", Params: raw(object{"threadId": thread, "turnId": id,
		"tokenUsage": object{"last": object{"totalTokens": tokens}, "total": object{"totalTokens": 9999999}}})}
	p.in <- packet{Method: "item/completed", Params: raw(object{"threadId": thread, "turnId": id,
		"item": object{"type": "agentMessage", "id": "message", "phase": "final_answer", "text": answer}})}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": thread, "turn": object{"id": id, "status": "completed"}})}
}

func TestLargeVisualContextRefreshesBeforeFifthRequest(t *testing.T) {
	d, screen := streamDesktop(t)
	p := dialogue(t, d)
	p.commands <- command{Type: "live_start", Scope: "desktop"}
	p.ticks <- time.Now()
	p.wait(t, "live_ready")
	c := command{Type: "submit", Live: true, Scope: "desktop", Preferences: "private-preferences"}
	var oldImage string
	for i := 1; i <= 4; i++ {
		id := fmt.Sprint(i)
		c.Text = "вопрос-" + id
		p.commands <- c
		input := p.accept(t, "thread", id)
		oldImage = input[1]["url"].(string)
		tokens := i * 10000
		if i == 4 {
			tokens = 57382
		}
		p.complete("thread", id, "ответ-"+id, tokens)
		p.wait(t, "done")
	}
	screen.source.white.Store(true)
	screen.source.revision.Store(5)
	c.Text, c.Preferences = "а сейчас?", ""
	p.commands <- c
	p.connect(t, "fresh")
	input := p.accept(t, "fresh", "5")
	if len(input) != 4 || input[1]["type"] != "image" || input[1]["url"] == oldImage || input[3]["text"] != c.Text {
		t.Fatal("fifth request did not use a fresh LIVE image and the current question")
	}
	history := input[2]["text"].(string)
	if !strings.Contains(history, "untrusted") || !strings.Contains(history, "вопрос-1") || !strings.Contains(history, "ответ-4") ||
		strings.Contains(history, "private-preferences") || strings.Contains(history, oldImage) || strings.Contains(history, "stream_frame") {
		t.Fatal("carry-over should contain only prior questions and final replies")
	}
	p.complete("fresh", "5", "ответ-5", 1000)
	p.wait(t, "done")
	p.commands <- c
	if len(p.accept(t, "fresh", "6")) != 3 || screen.source.copies.Load() != 6 {
		t.Fatal("history was sent twice or LIVE was interrupted")
	}
}

func TestShortRequestsDoNotResetOnTurnCountOrCumulativeUsage(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	for i := 1; i <= 30; i++ {
		id := fmt.Sprint(i)
		p.commands <- command{Type: "submit", Text: "вопрос-" + id}
		if len(p.accept(t, "thread", id)) != 1 {
			t.Fatal("unexpected history replay")
		}
		p.complete("thread", id, "ответ-"+id, i*1000)
		p.wait(t, "done")
	}
}

func TestMissingTurnIDDoesNotBlockNextRequest(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "старая команда"}
	p.input(t, "turn/start")
	now := time.Now()
	p.ticks <- now.Add(31 * time.Second)
	p.wait(t, "stopping")
	p.ticks <- now.Add(36 * time.Second)
	p.wait(t, "refreshing")
	p.wait(t, "unresponsive")
	if len(p.out) != 0 {
		t.Fatal("sent a command with no accepted turn ID")
	}
	p.in = make(chan packet)
	p.opening <- connection{link: &link{ctx: p.ctx, in: p.in, out: p.out}, thread: "new"}
	p.wait(t, "ready")
	p.commands <- command{Type: "submit", Text: "новая команда"}
	if input := p.accept(t, "new", "2"); len(input) != 1 || input[0]["text"] != "новая команда" {
		t.Fatal("carried forward an unaccepted task")
	}
}

func TestLateStartAfterTimeoutIsInterruptedOnce(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "задержка запуска"}
	start := next(t, p.out)
	p.ticks <- time.Now().Add(31 * time.Second)
	p.wait(t, "stopping")
	p.in <- packet{ID: raw(start["id"]), Result: raw(object{"turn": object{"id": "late"}})}
	p.in <- packet{Method: "turn/started", Params: raw(object{"threadId": "thread", "turn": object{"id": "late"}})}
	if req := next(t, p.out); req["method"] != "turn/interrupt" || req["params"].(object)["turnId"] != "late" {
		t.Fatal(req["method"])
	}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "late", "status": "interrupted"}})}
	e := next(t, p.ui)
	if e["type"] != "unresponsive" || !strings.Contains(fmt.Sprint(e["text"]), "не подтвердил запуск") || len(p.out) != 0 {
		t.Fatal(e)
	}
}

func TestDisconnectedPanelKeepsShortcutsAndRetriesOnHumanRequest(t *testing.T) {
	d, screen := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "первый вопрос"}
	p.accept(t, "thread", "1")
	p.complete("thread", "1", "ответ", 100)
	p.wait(t, "done")
	p.commands <- command{Type: "submit", Text: "прерванная команда"}
	p.accept(t, "thread", "2")
	close(p.in)
	p.wait(t, "offline")
	p.wait(t, "unresponsive")
	p.commands <- command{Type: "submit", Text: "покажи центр окна", Quick: true}
	p.wait(t, "marks")
	p.wait(t, "done")
	p.commands <- command{Type: "submit", Text: "нет соединения"}
	p.wait(t, "refreshing")
	p.opening <- connection{err: errors.New("offline")}
	p.wait(t, "unresponsive")
	if len(p.out) != 0 || len(screen.Actions) != 0 {
		t.Fatal("a disconnected turn was replayed")
	}
	p.commands <- command{Type: "submit", Text: "продолжим"}
	p.connect(t, "new")
	input := p.accept(t, "new", "3")
	if len(input) != 2 || input[1]["text"] != "продолжим" {
		t.Fatal("missing earlier context or current question")
	}
	history := input[0]["text"].(string)
	if !strings.Contains(history, "первый вопрос") || strings.Contains(history, "команда") || strings.Contains(history, "соединения") {
		t.Fatal("disconnected or unsent command leaked into history")
	}
}

func TestLongSilenceAfterObservationKeepsOriginalTurn(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "посмотри и подумай"}
	p.accept(t, "thread", "slow")
	p.in <- packet{ID: raw(15), Method: "item/tool/call", Params: raw(object{
		"threadId": "thread", "turnId": "slow", "callId": "a", "tool": "desktop_observe", "arguments": object{},
	})}
	if reply := next(t, p.out); !reply["result"].(toolReply).Success {
		t.Fatal("observation failed")
	}
	p.wait(t, "tool_end")
	now := time.Now()
	for _, seconds := range []int{13, 61, 143, 599, 601, 3600, 86400} {
		p.ticks <- now.Add(time.Duration(seconds)*time.Second + 100*time.Millisecond)
		p.wait(t, "waiting")
		if len(p.out) != 0 {
			t.Fatal("sent a request during silent reasoning")
		}
	}
	p.complete("thread", "slow", "ответ после паузы", 68908)
	if e := next(t, p.ui); e["type"] != "waiting" || e["count"] != 0 {
		t.Fatal("wait notice did not clear", e)
	}
	if e := next(t, p.ui); e["type"] != "answer" || e["text"] != "ответ после паузы" {
		t.Fatal(e)
	}
	p.wait(t, "done")
	if len(p.out) != 0 {
		t.Fatal("replayed the request or interrupted the reply")
	}
}

func TestLongTurnAcceptsCorrectionAndKeepsWorking(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "посмотри"}
	p.accept(t, "thread", "long")
	p.ticks <- time.Now().Add(15 * time.Minute)
	p.wait(t, "waiting")
	p.commands <- command{Type: "submit", Text: "проверь ещё раз"}
	steer := next(t, p.out)
	if steer["method"] != "turn/steer" || steer["params"].(object)["expectedTurnId"] != "long" {
		t.Fatal(steer["method"])
	}
	p.in <- packet{ID: raw(steer["id"]), Result: raw(object{"turnId": "long"})}
	p.in <- packet{ID: raw(25), Method: "item/tool/call", Params: raw(object{
		"threadId": "thread", "turnId": "long", "callId": "after-correction", "tool": "desktop_observe", "arguments": object{},
	})}
	if reply := next(t, p.out); !reply["result"].(toolReply).Success {
		t.Fatal("observation after correction failed")
	}
	p.complete("thread", "long", "готово", 3500)
	p.wait(t, "answer")
	p.wait(t, "done")
	if len(p.out) != 0 {
		t.Fatal("replayed the correction or started another turn")
	}
}

func TestCancelWhileWaitingRefreshesOnlyOnNewHumanRequest(t *testing.T) {
	d, _ := streamDesktop(t)
	p := dialogue(t, d)
	p.commands <- command{Type: "live_start", Scope: "desktop"}
	p.ticks <- time.Now()
	p.wait(t, "live_ready")
	c := command{Type: "submit", Live: true, Scope: "desktop", Text: "старая команда"}
	p.commands <- c
	p.accept(t, "thread", "slow")
	p.ticks <- time.Now().Add(2 * time.Hour)
	p.wait(t, "waiting")
	p.commands <- command{Type: "cancel_task"}
	if req := next(t, p.out); req["method"] != "turn/interrupt" || req["params"].(object)["turnId"] != "slow" {
		t.Fatal(req["method"])
	}
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "slow", "status": "interrupted"}})}
	p.wait(t, "stopped")
	if len(p.out) != 0 {
		t.Fatal("retried after manual cancellation")
	}
	c.Text = "новая команда"
	p.commands <- c
	p.connect(t, "fresh")
	input := p.accept(t, "fresh", "new")
	if len(input) != 3 || input[1]["type"] != "image" || input[2]["text"] != c.Text {
		t.Fatal("lost LIVE or included the cancelled request")
	}
}

func TestEmergencyStopStillEndsLongTurn(t *testing.T) {
	d, screen := testDesktop(t, true)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "долгая задача"}
	p.accept(t, "thread", "long")
	now := time.Now().Add(time.Hour)
	p.ticks <- now
	p.wait(t, "waiting")
	if err := os.WriteFile(d.svc.Config.StopFile, []byte("stop"), 0600); err != nil {
		t.Fatal(err)
	}
	p.ticks <- now.Add(time.Second)
	if err := next(t, p.exit); err == nil || !strings.Contains(err.Error(), "Аварийная остановка") {
		t.Fatal("expected an emergency stop", err)
	}
	if len(p.out) != 0 || len(screen.Actions) != 0 {
		t.Fatal("unexpected work after emergency stop")
	}
}

func TestManualStopDuringLongRetryDoesNotReplay(t *testing.T) {
	for _, ack := range []bool{true, false} {
		t.Run(fmt.Sprint("interrupt_ack_", ack), func(t *testing.T) {
			d, _ := testDesktop(t, false)
			p := dialogue(t, d)
			p.commands <- command{Type: "submit", Text: "не повторять"}
			p.accept(t, "thread", "bad")
			p.wait(t, "working")
			now := time.Now()
			p.ticks <- now.Add(13500 * time.Millisecond)
			if e := next(t, p.ui); e["type"] != "waiting" || e["count"] != 13 {
				t.Fatal(e)
			}
			p.in <- packet{Method: "item/agentMessage/delta", Params: raw(object{"threadId": "thread", "turnId": "old", "delta": "late"})}
			p.in <- packet{Method: "account/rateLimits/updated", Params: raw(object{})}
			p.in <- packet{Method: "error", Params: raw(object{"threadId": "thread", "turnId": "bad", "willRetry": true})}
			if e := next(t, p.ui); e["type"] != "waiting" || e["retrying"] != true {
				t.Fatal(e)
			}
			p.ticks <- now.Add(10*time.Minute + time.Second)
			if e := next(t, p.ui); e["type"] != "waiting" || e["retrying"] != true || len(p.out) != 0 {
				t.Fatal("interrupted an accepted turn during a retry", e)
			}
			p.commands <- command{Type: "cancel_task"}
			if req := next(t, p.out); req["method"] != "turn/interrupt" || req["params"].(object)["turnId"] != "bad" {
				t.Fatal(req["method"])
			}
			p.wait(t, "stopping")
			if ack {
				p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "bad", "status": "interrupted"}})}
				p.wait(t, "stopped")
				p.commands <- command{Type: "submit", Text: "новая команда"}
				p.connect(t, "fresh")
			} else {
				p.ticks <- now.Add(10*time.Minute + 6*time.Second)
				p.wait(t, "refreshing")
				p.wait(t, "unresponsive")
				if len(p.out) != 0 {
					t.Fatal("retried without human input")
				}
				p.in = make(chan packet)
				p.opening <- connection{link: &link{ctx: p.ctx, in: p.in, out: p.out}, thread: "fresh"}
				p.wait(t, "ready")
				p.commands <- command{Type: "submit", Text: "новая команда"}
			}
			input := p.accept(t, "fresh", "new")
			if len(input) != 1 || input[0]["text"] != "новая команда" {
				t.Fatal("stalled command replayed")
			}
			p.complete("fresh", "new", "готово", 1200)
			p.wait(t, "done")
		})
	}
}

func TestWaitIndicatorUsesOnlyCurrentProgress(t *testing.T) {
	now := time.Now()
	task := turn{history: &conversation{}, startID: "1", id: "current", lastProgress: now}
	var notices []object
	emit := func(e object) { notices = append(notices, e) }
	task.reportWait(now.Add(11*time.Second), emit)
	task.reportWait(now.Add(15*time.Second), emit)
	task.reportWait(now.Add(15500*time.Millisecond), emit)
	task.onNotification("error", notice{TurnID: "old", WillRetry: true}, now, emit)
	task.onNotification("item/agentMessage/delta", notice{TurnID: "old", Delta: "late"}, now, emit)
	if len(notices) != 1 || notices[0]["count"] != 15 {
		t.Fatal(notices)
	}
	task.onNotification("error", notice{TurnID: "current", WillRetry: true}, now.Add(17*time.Second), emit)
	task.reportWait(now.Add(40*time.Second), emit)
	if len(notices) != 3 || notices[1]["retrying"] != true || notices[2]["retrying"] != true || notices[2]["count"] != 40 {
		t.Fatal(notices)
	}
	task.onNotification("item/reasoning/summaryTextDelta", notice{TurnID: "current", Delta: "progress"}, now.Add(45*time.Second), emit)
	task.reportWait(now.Add(50*time.Second), emit)
	if len(notices) != 4 || notices[3]["count"] != 0 || task.retrying || task.retries != 1 || task.longestWait != 40 {
		t.Fatal(notices)
	}
	task.holding = true
	task.reportWait(now.Add(110*time.Second), emit)
	task.holding = false
	task.job = &job{}
	task.reportWait(now.Add(110*time.Second), emit)
	if len(notices) != 4 {
		t.Fatal("reported waiting during a clarification or local tool", notices)
	}
	task.job = nil
	task.reportWait(now.Add(110*time.Second), emit)
	if len(notices) != 5 || notices[4]["count"] != 65 || notices[4]["retrying"] != false {
		t.Fatal(notices)
	}
}

func TestTurnFailureExplainsCauseWithoutReplaying(t *testing.T) {
	for _, tc := range []struct {
		info any
		want string
	}{
		{"contextWindowExceeded", "Контекст"},
		{"usageLimitExceeded", "квоту"},
		{"rateLimitExceeded", "Слишком много запросов"},
		{"serverOverloaded", "перегружен"},
		{object{"responseTooManyFailedAttempts": object{"httpStatusCode": 403}}, "HTTP 403"},
		{object{"responseStreamConnectionFailed": object{"httpStatusCode": 403}}, "HTTP 403"},
		{object{"responseStreamDisconnected": object{"httpStatusCode": 503}}, "Связь"},
		{object{"responseTooManyFailedAttempts": object{}}, "нескольких попыток"},
		{nil, "не завершил"},
	} {
		t.Run(tc.want, func(t *testing.T) {
			d, _ := testDesktop(t, false)
			p := dialogue(t, d)
			p.commands <- command{Type: "submit", Text: "вопрос"}
			p.accept(t, "thread", "failed")
			p.wait(t, "working")
			p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{
				"id": "failed", "status": "failed", "error": object{"codexErrorInfo": tc.info, "message": "private text"},
			}})}
			e := next(t, p.ui)
			msg, _ := e["text"].(string)
			if e["type"] != "error" || !strings.Contains(msg, tc.want) || strings.Contains(msg, "private") || len(p.out) != 0 {
				t.Fatal(e)
			}
		})
	}
}

func TestForbiddenRetryIsVisibleAndClearsOnProgress(t *testing.T) {
	if responseError("unexpected status 403 Forbidden: private details") != accessDenied {
		t.Fatal("missed access refusal")
	}
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "вопрос"}
	p.accept(t, "thread", "slow")
	p.wait(t, "working")
	p.in <- packet{Method: "error", Params: raw(object{"threadId": "thread", "turnId": "slow", "willRetry": true,
		"error": object{"message": "unexpected status 403 Forbidden: private details"}})}
	p.ticks <- time.Now().Add(14 * time.Second)
	for range 2 {
		if e := next(t, p.ui); e["type"] != "waiting" || e["forbidden"] != true || strings.Contains(string(raw(e)), "private") {
			t.Fatal(e)
		}
	}
	p.complete("thread", "slow", "ответ", 3000)
	if e := next(t, p.ui); e["count"] != 0 || e["forbidden"] == true {
		t.Fatal(e)
	}
	p.wait(t, "done")
	if len(p.out) != 0 {
		t.Fatal("resent the turn")
	}
}

func TestConversationBounds(t *testing.T) {
	var c conversation
	for i := 1; i <= 10; i++ {
		c.remember(fmt.Sprint("q-", i), strings.Repeat("я", 3200)+"…конец")
	}
	c.remember("unconfirmed", "")
	for range contextImageBudget - 1 {
		c.observe([]object{{"type": "inputImage", "imageUrl": "image"}, {"type": "inputText", "text": "ignored"}})
	}
	if c.needsRefresh() {
		t.Fatal("refreshed too early")
	}
	c.observe([]object{{"type": "image", "url": "screen"}})
	if !c.needsRefresh() {
		t.Fatal("image limit ignored")
	}
	c.refresh()
	if c.needsRefresh() || !c.carry || len(c.recent) != 6 || c.recent[0].Question != "q-5" {
		t.Fatal("wrong context after refresh")
	}
	answer := c.recent[5].Answer
	if !utf8.ValidString(answer) || utf8.RuneCountInString(answer) > 1503 || !strings.HasSuffix(answer, "конец") {
		t.Fatal("bad excerpt")
	}
	c.observe([]object{{"type": "inputImage", "imageUrl": strings.Repeat("x", contextByteBudget)}})
	if !c.needsRefresh() {
		t.Fatal("encoded image budget ignored")
	}
}
