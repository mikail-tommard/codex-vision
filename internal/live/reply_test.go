package live

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestReplyHiddenAndDiscardedItemsStayPrivate(t *testing.T) {
	task := turn{}
	var got []object
	emit := func(e object) { got = append(got, e) }
	for _, item := range []object{
		{"id": "comment", "phase": "commentary"},
		{"id": "moderated", "phase": "final_answer", "moderation": object{"moderated": true}},
		{"id": "hidden", "phase": "final_answer", "moderation": object{"display": object{"mode": "hide"}}},
		{"id": "replaced", "phase": "final_answer", "moderation": object{"display": object{"mode": "replace"}}},
	} {
		item["type"] = "agentMessage"
		var n notice
		if err := json.Unmarshal(raw(object{"item": item}), &n); err != nil {
			t.Fatal(err)
		}
		task.handleReply("item/started", n, emit)
		n.Delta, n.ItemID = "private", n.Item.ID
		task.handleReply("item/agentMessage/delta", n, emit)
	}
	for _, id := range []string{"one", "two"} {
		var n notice
		n.Item.ID, n.Item.Type, n.Item.Phase = id, "agentMessage", "final_answer"
		task.handleReply("item/started", n, emit)
		task.reply.discard(emit)
	}
	for _, id := range []string{"comment", "moderated", "hidden", "replaced", "one", "two"} {
		var n notice
		n.Item.ID, n.Item.Type, n.Item.Text = id, "agentMessage", "private"
		task.handleReply("item/completed", n, emit)
	}
	if len(got) != 0 || task.answer != "" || !task.reply.first.IsZero() {
		t.Fatal("hidden answer delivered")
	}
}

func TestReplyStreamsOnlyTheActiveFinalItem(t *testing.T) {
	d, _ := testDesktop(t, false)
	p := dialogue(t, d)
	p.commands <- command{Type: "submit", Text: "подскажи"}
	p.accept(t, "thread", "one")
	p.wait(t, "working")
	item := func(method, id, phase, text string) {
		p.in <- packet{Method: method, Params: raw(object{"threadId": "thread", "turnId": "one",
			"item": object{"type": "agentMessage", "id": id, "phase": phase, "text": text}})}
	}
	delta := func(thread, turn, id, text string) {
		p.in <- packet{Method: "item/agentMessage/delta", Params: raw(object{
			"threadId": thread, "turnId": turn, "itemId": id, "delta": text})}
	}
	for _, phase := range []string{"commentary", "partial_answer", "", "unexpected"} {
		item("item/started", "hidden", phase, "")
		delta("thread", "one", "hidden", "private")
	}
	item("item/started", "A", "final_answer", "")
	delta("thread", "two", "A", "late")
	delta("bad", "one", "A", "wrong")
	delta("thread", "one", "B", "other")
	for _, text := range []string{"Текст", " **ответа**"} {
		delta("thread", "one", "A", text)
		if got := next(t, p.ui); got["type"] != "answer_delta" || got["text"] != text || got["id"] != "A" {
			t.Fatalf("wrong partial: %v", got)
		}
	}
	item("item/completed", "A", "final_answer", "Готовый ответ")
	if got := next(t, p.ui); got["type"] != "answer" || got["text"] != "Готовый ответ" {
		t.Fatal(got)
	}
	delta("thread", "one", "A", "stale")
	p.in <- packet{Method: "turn/completed", Params: raw(object{"threadId": "thread", "turn": object{"id": "one", "status": "completed"}})}
	if got := next(t, p.ui); got["type"] != "done" {
		t.Fatal(got)
	}
}

func TestReplyDiscardAndLegacyFallback(t *testing.T) {
	task := turn{started: time.Now()}
	var got []object
	emit := func(e object) { got = append(got, e) }
	var n notice
	n.Item.Type, n.Item.ID, n.Item.Phase, n.ItemID = "agentMessage", "a", "final_answer", "a"
	task.handleReply("item/started", n, emit)
	n.Delta = "первое"
	task.handleReply("item/agentMessage/delta", n, emit)
	n.Delta = strings.Repeat("x", 64<<10)
	task.handleReply("item/agentMessage/delta", n, emit)
	task.reply.discard(emit)
	n.Item.Text = "старое"
	task.handleReply("item/completed", n, emit)
	if len(got) != 2 || got[1]["type"] != "answer_clear" || task.answer != "" || elapsedMS(task.started, task.reply.first) < 0 {
		t.Fatal("discarded text became an answer")
	}
	n.Item.ID, n.Item.Phase, n.Item.Text = "legacy", "", "готово"
	task.handleReply("item/completed", n, emit)
	if task.answer != n.Item.Text || len(got) != 3 || got[2]["type"] != "answer" {
		t.Fatal("legacy reply lost")
	}
}
