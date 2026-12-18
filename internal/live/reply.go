package live

import (
	"strings"
	"time"
)

// The CLI also sends reasoning and commentary over this connection. Only
// stream an item explicitly identified as the final answer at its start.
type replyStream struct {
	id      string
	bytes   int
	retired map[string]bool
	first   time.Time
}

func (s *replyStream) retire(id string) {
	if id == "" {
		return
	}
	if s.retired == nil {
		s.retired = make(map[string]bool)
	}
	s.retired[id] = true
}

func (s *replyStream) discard(emit func(object)) {
	if s.id != "" {
		if s.bytes > 0 {
			emit(object{"type": "answer_clear", "id": s.id})
		}
		s.retire(s.id)
		s.id, s.bytes = "", 0
	}
}

func elapsedMS(start, event time.Time) int64 {
	if event.IsZero() {
		return -1
	}
	return event.Sub(start).Milliseconds()
}

func (s *replyStream) mark(text string) {
	if body := strings.TrimSpace(text); s.first.IsZero() && body != "" && body != "✓" {
		s.first = time.Now()
	}
}

func (t *turn) handleReply(method string, n notice, emit func(object)) {
	s := &t.reply
	item := n.Item
	m := item.Moderation
	visible := m == nil || (!m.Moderated && (m.Display == nil || m.Display.Mode == "show"))
	switch method {
	case "error":
		s.discard(emit)
	case "item/started":
		if item.Type != "agentMessage" || s.retired[item.ID] {
			return
		}
		if !visible || (item.Phase != "final_answer" && item.Phase != "") {
			s.retire(item.ID)
			if item.ID == s.id {
				s.discard(emit)
			}
			return
		}
		if s.id == item.ID {
			return
		}
		s.discard(emit)
		if item.Phase == "final_answer" && item.ID != "" {
			s.id = item.ID
		}
	case "item/agentMessage/delta":
		// Cap the preview. The full completed message remains authoritative.
		if s.id == "" || n.ItemID != s.id || n.Delta == "" || s.bytes >= 64<<10 {
			return
		}
		s.bytes += len(n.Delta)
		if s.bytes <= 64<<10 {
			s.mark(n.Delta)
			emit(object{"type": "answer_delta", "id": n.ItemID, "text": n.Delta})
		}
	case "item/completed":
		if item.Type != "agentMessage" || s.retired[item.ID] {
			return
		}
		s.retire(item.ID)
		// Older app-servers may omit phase. Never stream their unlabeled deltas.
		if !visible || (item.Phase != "final_answer" && item.Phase != "") || strings.TrimSpace(item.Text) == "" {
			if item.ID == s.id {
				s.discard(emit)
			}
			return
		}
		if s.id != "" && item.ID != s.id {
			s.discard(emit)
		}
		s.id, s.bytes = "", 0
		s.mark(item.Text)
		t.answer = excerpt(item.Text, 1500)
		emit(object{"type": "answer", "id": item.ID, "text": item.Text})
	}
}
