package live

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"
	"unicode"

	"example.com/codex-vision/internal/input"
	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
)

// These are predictable editing operations only. A sequence has no capture,
// launch, focus, coordinate, shell, submission or replay primitive of its own.
type sequenceStep struct {
	Action string                     `json:"action"`
	Key    string                     `json:"key,omitempty"`
	Keys   []string                   `json:"keys,omitempty"`
	Text   string                     `json:"text,omitempty"`
	Target *mcpserver.ControlSelector `json:"target,omitempty"`
}
type sequenceBatch struct {
	Repeat *int           `json:"repeat,omitempty"`
	Steps  []sequenceStep `json:"steps"`
}
type sequenceRequest struct {
	View     string          `json:"view_id,omitempty"`
	After    string          `json:"after,omitempty"`
	Batches  []sequenceBatch `json:"batches,omitempty"`
	PlanNext bool            `json:"plan_next,omitempty"`
}

func sequenceTool() object {
	str := object{"type": "string"}
	target := object{"type": "object", "properties": object{"label": str, "role": str}, "required": []string{"label"}, "additionalProperties": false}
	step := object{"type": "object", "additionalProperties": false, "required": []string{"action"}, "properties": object{
		"action": object{"type": "string", "enum": []string{"press", "hotkey", "type", "click"}},
		"key":    str, "keys": object{"type": "array", "items": str, "maxItems": 5}, "text": str, "target": target,
	}}
	batch := object{"type": "object", "additionalProperties": false, "required": []string{"steps"}, "properties": object{
		"steps":  object{"type": "array", "items": step, "minItems": 1, "maxItems": 12},
		"repeat": object{"type": "integer", "minimum": 1, "maximum": 12},
	}}
	return object{"type": "function", "name": "vision_sequence",
		"description": "Run predictable edits in one confirmed foreground window. Supply view_id and batches. Repeat e.g. CMD+D on a selected design. Each batch needs a fresh stable visual change before the next. Up to 12 batches and 48 actions across all calls in the chain. Use typing, editing keys, or exact observed target label clicks. Never submit, delete, switch apps or guess positions. For long work, plan_next=true returns a pending token. While running, append independent batches using after=latest_token and optionally plan_next=true again. Each token is single use. Collect with after=latest_token and no plan_next before reporting success.",
		"inputSchema": object{"type": "object", "additionalProperties": false, "properties": object{
			"view_id": str, "after": str, "batches": object{"type": "array", "items": batch, "maxItems": 12}, "plan_next": object{"type": "boolean"},
		}}}
}

func (s sequenceStep) permission() string {
	switch s.Action {
	case "click":
		if s.Key != "" || len(s.Keys) > 0 || s.Text != "" || s.Target == nil || strings.TrimSpace(s.Target.Label) == "" ||
			len(s.Target.Label) > 512 || len(s.Target.Role) > 128 || strings.IndexFunc(s.Target.Label+s.Target.Role, unicode.IsControl) >= 0 {
			return ""
		}
		return "mouse_click"
	case "type":
		if s.Key != "" || len(s.Keys) > 0 || s.Target != nil || input.ValidateText(s.Text) != nil || strings.IndexFunc(s.Text, unicode.IsControl) >= 0 {
			return ""
		}
		return "keyboard_type"
	case "press":
		if len(s.Keys) > 0 || s.Text != "" || s.Target != nil || input.ValidateKeys([]string{s.Key}) != nil {
			return ""
		}
		switch strings.ToUpper(s.Key) {
		case "LEFT", "RIGHT", "UP", "DOWN", "HOME", "END", "TAB", "SPACE":
			return "keyboard_press"
		}
	case "hotkey":
		if s.Key != "" || s.Text != "" || s.Target != nil || len(s.Keys) < 2 || input.ValidateKeys(s.Keys) != nil {
			return ""
		}
		// Editing shortcuts, not application switching or confirmation keys.
		keys := strings.ToUpper(strings.Join(s.Keys, "+"))
		switch keys {
		case "CMD+D", "CMD+G", "CMD+SHIFT+G", "CMD+B", "CMD+I", "CMD+U", "CMD+A",
			"SHIFT+RIGHT", "SHIFT+LEFT", "SHIFT+UP", "SHIFT+DOWN", "SHIFT+TAB", "OPTION+RIGHT", "OPTION+LEFT":
			return "keyboard_hotkey"
		}
	}
	return ""
}

type sequencePlan struct {
	view     string
	batches  [][]sequenceStep
	actions  int
	textSize int
	verified func(checked int)
}

type sequenceProgress struct {
	turn    *turn
	checked int
}

func (t *turn) runningSequence() bool {
	return t.plan != nil || (t.job != nil && t.job.sequence)
}

func (d *Desktop) compileSequence(raw json.RawMessage, previous *pendingSequence) (sequencePlan, bool, error) {
	var req sequenceRequest
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if d.svc.Config.Mode != "assist" || !d.allowed["desktop_act"] || !d.svc.Config.Images || len(raw) > 131072 ||
		dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF {
		return sequencePlan{}, false, fmt.Errorf("Unavailable or invalid editing sequence")
	}
	plan := sequencePlan{view: req.View}
	prior := 0
	if previous == nil {
		if req.View == "" || req.After != "" || len(req.Batches) == 0 {
			return plan, false, fmt.Errorf("Provide a fresh foreground view_id and batches")
		}
	} else {
		if req.After != previous.token || req.View != "" || (req.PlanNext && len(req.Batches) == 0) {
			return plan, false, fmt.Errorf("Collect the pending sequence with its exact after token")
		}
		prior, plan.actions, plan.textSize = previous.batches, previous.actions, previous.textSize
	}
	for _, batch := range req.Batches {
		n := 1
		if batch.Repeat != nil {
			n = *batch.Repeat
		}
		if n < 1 || n > 12 || len(batch.Steps) < 1 || len(batch.Steps) > 12 || prior+len(plan.batches)+n > 12 || plan.actions+n*len(batch.Steps) > 48 {
			return plan, false, fmt.Errorf("Sequence exceeds its local batch or action budget")
		}
		for _, s := range batch.Steps {
			tool := s.permission()
			if tool == "" || !slices.Contains(d.svc.Config.Allow, tool) || !platform.Supports(d.svc.Desktop, tool) {
				return plan, false, fmt.Errorf("Unsupported editing step or missing permission. No sequence input posted")
			}
			plan.textSize += n * len(s.Text)
			if plan.textSize > 16384 {
				return plan, false, fmt.Errorf("Sequence text budget exceeded")
			}
		}
		plan.actions += n * len(batch.Steps)
		for range n {
			plan.batches = append(plan.batches, batch.Steps)
		}
	}
	return plan, req.PlanNext, nil
}

type sequenceState struct {
	view, window     string
	completed, steps int
	result           toolReply
}
type pendingSequence struct {
	token                      string
	batches, actions, textSize int
	cancel                     context.CancelFunc
	done                       chan sequenceState
}

func (s *sequenceState) stop(why string) sequenceState {
	s.result = message(false, fmt.Sprintf("Stopped after %d visually checked batches (%d completed steps). %s Input may have posted. Inspect the screen. Do not retry.", s.completed, s.steps, why))
	return *s
}

// Serialize only the actual inputs. The model may prepare the next request
// concurrently, but no continuation can use the previous view before it has
// been checked. The same MCP path enforces grants, prompts and input budgets.
func (d *Desktop) runSequence(ctx context.Context, plan sequencePlan, previous *pendingSequence, scope, speed string) sequenceState {
	s := sequenceState{view: plan.view}
	if previous != nil {
		defer previous.cancel()
		select {
		case <-ctx.Done():
			return s.stop("Cancelled.")
		case s = <-previous.done:
			if !s.result.Success || len(plan.batches) == 0 {
				return s
			}
		}
	}
	for _, steps := range plan.batches {
		if ctx.Err() != nil {
			return s.stop("Cancelled.")
		}
		id := d.svc.LiveInputWindow(ctx)
		if id == "" || (s.window != "" && s.window != id) || (scope != "" && scope != "desktop" && id != scope) {
			return s.stop("Foreground changed.")
		}
		if _, err := d.svc.OverlayView(ctx, s.view); err != nil {
			return s.stop("Stale foreground view.")
		}
		s.window = id
		args, err := json.Marshal(object{"view_id": s.view, "steps": steps, "result_mode": "image", "coordinates": "image"})
		if err != nil {
			return s.stop("Invalid plan.")
		}
		r := d.call(ctx, "desktop_act", args, speed)
		var meta struct {
			View struct {
				ID string `json:"view_id"`
			} `json:"view"`
			Window      string                       `json:"window_id"`
			Steps       int                          `json:"completed_steps"`
			Interaction observation.ActionWaitResult `json:"interaction"`
		}
		if len(r.Items) == 0 {
			return s.stop("Missing action result.")
		}
		text, _ := r.Items[0]["text"].(string)
		if json.Unmarshal([]byte(text), &meta) != nil {
			return s.stop("Cannot verify action result.")
		}
		s.steps += meta.Steps
		v := meta.Interaction
		if ctx.Err() != nil || !r.Success || meta.Steps != len(steps) || meta.Window != id || !v.Posted || v.TimedOut ||
			!v.OwnChangeObserved || meta.View.ID == "" || meta.View.ID == s.view || !r.hasImage() {
			return s.stop("Missing stable change or incomplete input.")
		}
		s.view = meta.View.ID
		s.completed++
		s.result = r
		if plan.verified != nil {
			plan.verified(s.completed)
		}
	}
	s.result.Items = append(s.result.Items, object{"type": "inputText", "text": fmt.Sprintf("Finished %d batches, %d steps. Visual transitions only. Inspect the final image for task success. Do not replay.", s.completed, s.steps)})
	return s
}

func (t *turn) startSequence(d *Desktop, plan sequencePlan, token string) {
	previous := t.plan
	ctx, cancel := context.WithTimeout(t.ctx, 60*time.Second)
	p := &pendingSequence{token: token, batches: len(plan.batches), actions: plan.actions, textSize: plan.textSize, cancel: cancel, done: make(chan sequenceState, 1)}
	if previous != nil {
		p.batches += previous.batches
		// Holding or stopping the newest token also interrupts any input
		// still in flight at the head of the chain.
		p.cancel = func() {
			cancel()
			previous.cancel()
		}
	}
	t.plan = p
	go func() {
		defer cancel()
		p.done <- d.runSequence(ctx, plan, previous, t.scope, t.speed)
	}()
}
