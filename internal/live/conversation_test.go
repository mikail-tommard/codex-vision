package live

import (
	"context"
	"errors"
	"fmt"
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
}

func dialogue(t *testing.T, d *Desktop) *dialoguePanel {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	p := &dialoguePanel{
		panelFixture: &panelFixture{make(chan packet), make(chan object, 16), make(chan object, 64), make(chan command)},
		ctx:          ctx, ticks: make(chan time.Time), opening: make(chan connection, 1),
	}
	rpc := &link{ctx: ctx, in: p.in, out: p.out, reopen: func() <-chan connection { return p.opening }}
	exit := make(chan error, 1)
	go func() {
		exit <- interactOnTicks(ctx, rpc, "thread", d, p.commands, func(e object) { p.ui <- e }, p.ticks)
	}()
	t.Cleanup(func() { cancel(); next(t, exit) })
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
			tokens = 164705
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

func TestUnresponsiveTurnDoesNotReplay(t *testing.T) {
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
			p.ticks <- now.Add(61 * time.Second)
			if req := next(t, p.out); req["method"] != "turn/interrupt" || req["params"].(object)["turnId"] != "bad" {
				t.Fatal(req["method"])
			}
			p.wait(t, "stopping")
			if ack {
				p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "bad", "status": "interrupted"}})}
				p.wait(t, "unresponsive")
				p.commands <- command{Type: "submit", Text: "новая команда"}
				p.connect(t, "fresh")
			} else {
				p.ticks <- now.Add(66 * time.Second)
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

func TestQuietDeadlineUsesOnlyCurrentProgress(t *testing.T) {
	now := time.Now()
	task := turn{history: &conversation{}, startID: "1", id: "current", lastProgress: now}
	var notices []int
	emit := func(e object) { notices = append(notices, e["count"].(int)) }
	if task.silent(now.Add(15*time.Second), emit) || task.silent(now.Add(15500*time.Millisecond), emit) ||
		len(notices) != 1 || notices[0] != 15 {
		t.Fatal(notices)
	}
	task.onNotification("item/reasoning/summaryTextDelta", notice{TurnID: "current", Delta: "progress"}, now.Add(45*time.Second), emit)
	if len(notices) != 2 || notices[1] != 0 || task.silent(now.Add(70*time.Second), emit) {
		t.Fatal(notices)
	}
	task.holding = true
	if task.silent(now.Add(110*time.Second), emit) {
		t.Fatal("interrupted a human clarification")
	}
	task.holding = false
	task.job = &job{}
	if task.silent(now.Add(110*time.Second), emit) {
		t.Fatal("interrupted a running local tool")
	}
	task.job = nil
	if !task.silent(now.Add(110*time.Second), emit) {
		t.Fatal("ignored a stalled response")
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
