package live

import (
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/observation"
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
	return d.captureForeground(ctx, expected, speed).initialImage()
}

func (d *Desktop) captureForeground(ctx context.Context, expected, speed string) toolReply {
	ctx, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
	defer cancel()
	id := d.svc.LiveInputWindow(ctx)
	if id == "" || (expected != "" && id != expected) {
		return toolReply{}
	}
	args, _ := json.Marshal(object{"window_id": id})
	return d.call(ctx, "desktop_observe", args, speed)
}

func (d *Desktop) afterFocus(ctx context.Context, raw json.RawMessage, speed string, r *toolReply) {
	var args struct {
		ID string `json:"window_id"`
	}
	if !r.Success || r.hasImage() || json.Unmarshal(raw, &args) != nil || args.ID == "" {
		return
	}
	fresh := d.captureForeground(ctx, args.ID, speed)
	view := fresh.initialImage()
	if len(view) == 2 {
		r.imageKey = fresh.imageKey
		r.Items = append(r.Items, object{"type": "inputText", "text": view[0]["text"]},
			object{"type": "inputImage", "imageUrl": view[1]["url"]})
	}
}

// The timeout image option controls which pixels to return, not how long
// to wait. Keep explicit deadlines and all readiness checks intact.
func rapidChangeWait(args map[string]json.RawMessage) bool {
	if !defaultVisualWait(args) {
		return false
	}
	switch string(args["wait_for"]) {
	case "", `"change"`, `""`:
	default:
		return false
	}
	var settle int
	if v := args["settle_ms"]; v != nil && json.Unmarshal(v, &settle) != nil {
		return false
	}
	return settle == 0 || (settle >= 100 && settle <= 350)
}

func defaultVisualWait(args map[string]json.RawMessage) bool {
	for _, k := range []string{"ready_when", "expect", "watch_region"} {
		if args[k] != nil {
			return false
		}
	}
	return args["wait_ms"] == nil || string(args["wait_ms"]) == "0"
}

// Only an ordinary, standalone Live action can use the shorter wait. Local
// sequences must still see a stable transition before posting another batch.
func (d *Desktop) panelTool(ctx context.Context, name string, raw json.RawMessage, call panelCall) toolReply {
	if name != "desktop_act" || !call.quick || (call.speed != "rapid" && call.speed != "fast") {
		return d.scopeTool(ctx, name, raw, call)
	}
	var args map[string]json.RawMessage
	if len(raw) > 131072 || json.Unmarshal(raw, &args) != nil || args == nil {
		return d.scopeTool(ctx, name, raw, call)
	}
	// Nullable optional arguments from CLI versions with strict schemas
	// have the same meaning as omission. Never drop a real predicate.
	for _, k := range []string{"ready_when", "expect", "watch_region", "wait_for", "wait_ms", "settle_ms", "image_on_timeout"} {
		if string(args[k]) == "null" || ((k == "settle_ms" || k == "wait_ms") && string(args[k]) == "0") {
			delete(args, k)
		}
	}
	ordinary := rapidChangeWait(args)
	if !ordinary && !(defaultVisualWait(args) && string(args["wait_for"]) == `"response"`) {
		return d.scopeTool(ctx, name, raw, call)
	}
	if ordinary {
		settle := 100
		if call.speed == "fast" {
			settle = 200
		}
		if ms := args["settle_ms"]; ms != nil {
			_ = json.Unmarshal(ms, &settle)
		}
		// Respect the requested stability time, plus an allowance for
		// application rendering and the panel's capture cadence.
		budget := settle + 280
		if call.speed == "fast" {
			budget += 300
		}
		args["wait_ms"], _ = json.Marshal(min(budget, max(100, d.svc.Config.TimeoutMS-500)))
		if call.speed == "rapid" && args["image_on_timeout"] == nil {
			var id string
			if json.Unmarshal(args["view_id"], &id) == nil && id != "" {
				defer d.svc.BeginLiveEditReview(id)()
			}
		}
	}
	request, err := json.Marshal(args)
	if err != nil {
		return message(false, "Invalid action arguments")
	}
	r := d.scopeTool(ctx, name, request, call)
	if !r.Success || r.hasImage() || ctx.Err() != nil || len(r.Items) != 1 || args["image_on_timeout"] != nil {
		return r
	}
	var meta struct {
		Window      string                       `json:"window_id"`
		Completed   int                          `json:"completed_steps"`
		Interaction observation.ActionWaitResult `json:"interaction"`
	}
	var steps []json.RawMessage
	value, _ := r.Items[0]["text"].(string)
	if json.Unmarshal([]byte(value), &meta) != nil || json.Unmarshal(args["steps"], &steps) != nil ||
		meta.Window == "" || (call.scope != "" && call.scope != "desktop" && call.scope != meta.Window) ||
		meta.Completed == 0 || meta.Completed != len(steps) || !meta.Interaction.Posted || meta.Interaction.MayHaveChanged {
		return r
	}
	a := meta.Interaction
	small := ordinary && a.NeedsReview && a.Stage == "review_small_edit"
	timedOut := a.TimedOut && (a.Stage == "waiting_own_change" || (!ordinary && a.Stage == "waiting_subsequent_change"))
	if !small && !timedOut {
		return r
	}
	reason := "The visual change detector timed out."
	if small {
		reason = "A small edit was detected locally. The outcome is unverified."
	}
	return d.appendPinnedView(ctx, call, meta.Window, reason+" Do not retry input.", r)
}

// Only this specific preflight failure proves that no click was attempted.
// Never infer that from a generic stale reference or timeout.
func (d *Desktop) afterRejectedClick(ctx context.Context, call panelCall, r toolReply) toolReply {
	if r.Success || len(r.Items) != 1 || ctx.Err() != nil {
		return r
	}
	var meta struct {
		Window      string                       `json:"window_id"`
		Consumed    bool                         `json:"view_consumed"`
		Completed   int                          `json:"completed_steps"`
		Observation observation.Status           `json:"observation"`
		Interaction observation.ActionWaitResult `json:"interaction"`
	}
	text, _ := r.Items[0]["text"].(string)
	if json.Unmarshal([]byte(text), &meta) != nil || !meta.Consumed || meta.Completed != 0 ||
		meta.Interaction.Stage != "click_target_changed" || meta.Interaction.Attempted ||
		meta.Interaction.Posted || meta.Interaction.MayHaveChanged {
		return r
	}
	status := d.svc.Observer.Status()
	if status.ID != meta.Observation.ID || status.FocusVersion != meta.Observation.FocusVersion {
		return r
	}
	return d.appendPinnedView(ctx, call, meta.Window,
		"The target area changed before input. No click was sent. Discard the old coordinates. Reassess the target and original authorization from the new view. Stop if uncertain.", r)
}

// One independent observation, with the original window and sharing scope
// verified on both sides of the capture. This never repeats an action.
func (d *Desktop) appendPinnedView(ctx context.Context, call panelCall, window, reason string, r toolReply) toolReply {
	status := d.svc.Observer.Status()
	if window == "" || (call.scope != "" && call.scope != "desktop" && call.scope != window) ||
		status.State != "running" || status.WatchWindowID != window ||
		status.WatchRegion == nil || *status.WatchRegion != status.CaptureBounds {
		return r
	}
	_, _, previous, epoch, err := d.svc.Observer.FocusState(status.ID)
	if err != nil || epoch != status.FocusVersion || previous == nil || previous.ID != window {
		return r
	}
	check, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
	defer cancel()
	if d.svc.LiveRefreshWindow(check, *previous) != window {
		return r
	}
	pinned, _ := json.Marshal(object{"window_id": window})
	fresh := d.call(check, "desktop_observe", pinned, call.speed)
	view := fresh.initialImage()
	if len(view) == 2 && d.svc.LiveRefreshWindow(check, *previous) == window && check.Err() == nil {
		r.imageKey = fresh.imageKey
		r.Items = append(r.Items, object{"type": "inputText", "text": reason + " A separate desktop_observe was just completed. Inspect this NEW image now. " + view[0]["text"].(string)},
			object{"type": "inputImage", "imageUrl": view[1]["url"]})
	}
	return r
}

// Each observation really ran. Retain all fresh metadata, including the new
// view ID, but avoid resending exactly the same image on consecutive reads.
// Never suppress an action result, an initial image or a human correction.
func (t *turn) compactObservation(r *toolReply) {
	previous := t.lastImage
	t.lastImage = r.imageKey
	if !t.quick || !r.Success || !r.observed || previous == ([32]byte{}) || previous != r.imageKey ||
		len(r.Items) != 2 || r.Items[1]["type"] != "inputImage" {
		return
	}
	r.Items[1] = object{"type": "inputText", "text": "Fresh capture confirmed the exact same image in the same window. Use the preceding pixels with this NEW view_id. Do not poll again for the same result or replay input."}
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
	if f == nil || !r.Success || r.skipPassive || r.hasImage() || !d.svc.Config.Images || ctx.Err() != nil || time.Now().Before(f.earliest) {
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
