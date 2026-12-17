package live

import (
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"example.com/codex-vision/internal/mcpserver"
)

// Match the entire request, including common dictated variants. A mention
// inside a quote, a negation or a longer task cannot trigger a screenshot.
var visualQuestion = regexp.MustCompile(
	`^(?:(?:кратко )?(?:опиши|посмотри|скажи|расскажи),? )?` +
		`что (?:у меня |ты )?(?:сейчас )?(?:видишь |видно |открыто |происходит )?` +
		`(?:на (?:моем )?экране|в (?:(?:этом|активном|текущем) )?окне)` +
		`(?:[.?,] ответь (?:кратко|одной фразой|одним предложением))?$`)

func asksToSeeWindow(text string) bool {
	if len(text) > 400 || strings.ContainsAny(text, "\r\n\t") {
		return false
	}
	words := strings.ToLower(strings.TrimRight(strings.TrimSpace(text), ".?!"))
	switch words {
	case "посмотри на экран", "опиши экран", "опиши активное окно", "опиши это окно",
		"what's on my screen", "what is on my screen", "what do you see on my screen", "look at my screen",
		"describe my screen", "describe the active window", "what's in this window":
		return true
	}
	return visualQuestion.MatchString(strings.ReplaceAll(words, "ё", "е"))
}

// Retain only the opaque foreground ID from the last answered screen
// question. A short follow-up must revalidate it before reading any pixels.
type recentQuestion struct {
	window string
	until  time.Time
}

func (q recentQuestion) followUp(c command, now time.Time) string {
	if !c.Quick || c.Feed || c.Live || c.Resume || c.Scope != "" || !now.Before(q.until) {
		return ""
	}
	switch strings.ToLower(strings.TrimRight(strings.TrimSpace(c.Text), ".?!")) {
	case "а сейчас", "а теперь", "а сейчас что видно", "а теперь что видно", "and now", "what about now":
		return q.window
	}
	return ""
}

// Only final human messages reach this path. Never infer a screen request
// from partial speech, the model's output or audio from applications.
func (t *turn) wantsFrame(images bool) bool {
	if !images || (t.stream == nil && t.frames >= 12) {
		return false
	}
	if t.resumeWindow != "" || t.scope != "" || t.feed || t.followWindow != "" {
		return true
	}
	if !t.quick {
		return false
	}
	text := t.buffered
	if text == "" {
		text = t.pending
	}
	return asksToSeeWindow(text)
}

// Avoid spending a model round trip just to observe an already focused
// window. The optional view is produced by the same MCP call as an explicit
// observation. An overview is never converted into an input view.
func (d *Desktop) foregroundView(ctx context.Context, expected, speed string) []object {
	ctx, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
	defer cancel()
	id := d.svc.LiveInputWindow(ctx)
	if id == "" || (expected != "" && id != expected) {
		return nil
	}
	args, _ := json.Marshal(object{"window_id": id})
	return d.call(ctx, "desktop_observe", args, speed).initialImage()
}

func (d *Desktop) afterFocus(ctx context.Context, raw json.RawMessage, speed string, r *toolReply) {
	var args struct {
		ID string `json:"window_id"`
	}
	if !r.Success || r.hasImage() || json.Unmarshal(raw, &args) != nil || args.ID == "" {
		return
	}
	view := d.foregroundView(ctx, args.ID, speed)
	if len(view) == 2 {
		r.Items = append(r.Items, object{"type": "inputText", "text": view[0]["text"]},
			object{"type": "inputImage", "imageUrl": view[1]["url"]})
	}
}

// The app server can cancel in-flight generation on turn/steer. A passive
// observation must travel in a result the model is already waiting for.
// The display stream retains only the latest local surface while it thinks.
type frameRequest struct {
	scope    string
	stream   *mcpserver.LiveStream
	previous *mcpserver.LiveSnapshot
	after    uint64
	earliest time.Time
}

// Copy mutable state on the session loop before the tool worker starts.
func (t *turn) frameForResult() *frameRequest {
	if !t.feed || t.holding || !t.stopping.IsZero() ||
		(t.stream == nil && (t.frames >= 12 || t.samples >= 11)) {
		return nil
	}
	return &frameRequest{t.scope, t.stream, t.snapshot, t.after, t.lastFeed.Add(1500 * time.Millisecond)}
}

func (r toolReply) hasImage() bool {
	for _, item := range r.Items {
		if item["type"] == "inputImage" {
			return true
		}
	}
	return false
}

// An action or observation may already include a fresh, actionable image.
// Never replace it with a read-only overview or send two different views.
func (f *frameRequest) attach(ctx context.Context, d *Desktop, r *toolReply) {
	if f == nil || !r.Success || r.hasImage() || !d.svc.Config.Images || ctx.Err() != nil || time.Now().Before(f.earliest) {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	if f.scope == "" {
		if s := d.svc.Observer.Status(); s.State != "running" || s.Sequence <= f.after {
			return
		}
		r.sampled = true
		seq, items := d.feed(ctx, f.after)
		if seq > f.after && ctx.Err() == nil {
			r.sequence = seq
			r.Items = append(r.Items, items...)
		}
		return
	}
	if f.stream != nil {
		rev, err := f.stream.Revision(ctx)
		if err != nil || rev <= f.after {
			return
		}
	}
	r.sampled = true
	view := d.screenFrom(ctx, f.scope, f.stream, f.previous)
	shot := view.Snapshot
	if shot == nil || ctx.Err() != nil {
		return
	}
	r.sequence = shot.Sequence
	if !view.Success || (f.previous != nil && f.previous.Digest == shot.Digest) {
		return
	}
	r.Snapshot = shot
	r.Items = append(r.Items, view.Items...)
}

// Commit only on the session loop, after obsolete/cancelled results have
// been discarded. A duplicate may advance the sequence but never the view.
func (t *turn) recordFrame(r toolReply, d *Desktop) bool {
	if !r.Success {
		return false
	}
	if r.sampled {
		t.samples++
		t.after = max(t.after, r.sequence)
	}
	sent := r.hasImage()
	if r.sampled || sent {
		t.lastFeed = time.Now()
	}
	if r.Snapshot != nil {
		t.snapshot = r.Snapshot
		t.after = max(t.after, r.Snapshot.Sequence)
	}
	if sent && t.scope == "" && !r.sampled {
		t.after = d.svc.Observer.Status().Sequence
	}
	return sent && (r.sampled || t.stream != nil)
}
