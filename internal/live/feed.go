package live

import (
	"context"
	"encoding/json"
	"time"

	"example.com/codex-vision/internal/mcpserver"
)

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
