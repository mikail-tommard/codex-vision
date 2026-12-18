package mcpserver

import (
	"context"
	"fmt"
	"reflect"
	"slices"
	"sync"
	"time"

	"example.com/codex-vision/internal/observation"
	"example.com/codex-vision/internal/platform"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type agentView struct {
	ID                      string
	Window                  platform.Window
	ObservationID           string
	FocusVersion            uint64
	Region                  platform.Rect
	Expires                 time.Time
	Controls                map[string]platform.UIControl
	MaxNodes                int
	IncludeControls         bool
	FocusAttempted          bool
	ImageBounds             platform.Rect
	ImageWidth, ImageHeight int
	ImageSequence           uint64
	ClickReference          *observation.ClickReference
	ObservedSequence        uint64
	ObservedControls        platform.ControlSnapshot
	ControlsRevision        string
	ControlsAvailable       bool
	Context                 *platform.UIContext
}
type agentViews struct {
	mu      sync.Mutex
	current *agentView
	review  *agentView // only while the host is requesting a standalone edit
}

type DesktopObserveArgs struct {
	SinceControlsRevision string         `json:"since_controls_revision,omitempty" jsonschema:"Last controls_revision received. If unchanged, reuse target IDs only with the newly returned view_id"`
	Mode                  string         `json:"mode,omitempty" jsonschema:"New observation: task (default) or continuous only on explicit user request. Existing stream mode cannot be changed here"`
	IncludeControls       *bool          `json:"include_controls,omitempty" jsonschema:"Read and return UI controls: default false in compact, true in full. Enable for target_id or discovering UI predicates; unnecessary for visual keyboard tasks"`
	WindowID              string         `json:"window_id,omitempty" jsonschema:"Default current foreground window; never activates or switches applications"`
	ID                    string         `json:"observation_id,omitempty"`
	After                 uint64         `json:"after_sequence,omitempty"`
	CaptureRegion         *platform.Rect `json:"capture_region,omitempty" jsonschema:"Fixed desktop-coordinate capture bounds for a new observation, including preview. watch_region selects attention within these bounds."`
	Region                *platform.Rect `json:"watch_region,omitempty"`
	WaitMS                *int           `json:"wait_ms,omitempty" jsonschema:"0..30000, default 0: unchanged result has no image; use bounded long polling when awaiting a new state"`
	IntervalMS            int            `json:"interval_ms,omitempty" jsonschema:"New task capture interval 250..10000ms; default 1000; ignored for an existing stream"`
	MinDeliveryMS         int            `json:"min_delivery_ms,omitempty" jsonschema:"New task delivery interval 250..60000ms; default 3000"`
	Preview               bool           `json:"preview,omitempty" jsonschema:"Default false; used only when starting a new task observation"`
	IncludeFields         bool           `json:"include_fields,omitempty" jsonschema:"Request fresh text-field IDs only for form tasks; values omitted"`
	Labels                []string       `json:"labels,omitempty"`
	MaxNodes              int            `json:"max_nodes,omitempty" jsonschema:"AX traversal bound 1..1000, default 500"`
}
type DesktopActArgs struct {
	SinceControlsRevision string         `json:"since_controls_revision,omitempty" jsonschema:"Last controls_revision received. If unchanged, reuse target IDs only with the newly returned view_id"`
	WatchRegion           *platform.Rect `json:"watch_region,omitempty" jsonschema:"Optional task region chosen from this view; must fit both the pinned window and existing capture. Changes attention in the same action call"`
	ViewID                string         `json:"view_id"`
	Steps                 []DesktopStep  `json:"steps"`
	Coordinates           string         `json:"coordinates,omitempty" jsonschema:"desktop (default) or image: x/y relative to the image returned in this view; target_id ignores this option"`
	Refocus               *bool          `json:"refocus,omitempty" jsonschema:"Default true: at most one policy-authorized preflight focus when a different window is active; never retries native focus failure or batch input"`
	Expect                *ExpectedState `json:"expect,omitempty"`
	ReadyWhen             *ReadyWhen     `json:"ready_when,omitempty"`
	WaitFor               string         `json:"wait_for,omitempty" jsonschema:"change (default): own stable result, including 2048. response: two visual phases only when awaiting a separate response; not proof of an opponent turn"`
	ResultMode            string         `json:"result_mode,omitempty"`
	Motion                string         `json:"motion,omitempty"`
	SettleMS              int            `json:"settle_ms,omitempty" jsonschema:"100..2000ms; omitted or 0 uses 350ms"`
	WaitMS                int            `json:"wait_ms,omitempty" jsonschema:"100..30000ms; omitted or 0 uses local default up to 25000ms"`
	ImageOnTimeout        bool           `json:"image_on_timeout,omitempty"`
}

func (v *Service) registerAgent(s *mcp.Server) {
	bind(s, v, "desktop_observe", "Confirm active window; return one fresh scoped image and view_id. Optional include_controls/fields provide UI references. Starts observation if needed (task default, continuous by explicit request); preserves existing stream. Unchanged state omits image. UI metadata is non-atomic, not input authorization.", true, v.desktopObserve)
	bind(s, v, "desktop_act", "Act once from a fresh desktop_observe view. For a right click use a click step with button=right. Resolve target_id by a unique fresh structural control match, or convert explicit image coordinates. Pin window/process/geometry and consume the view before the batch; at most one authorized preflight focus. Use expect for a native UI postcondition, result_mode=image for visual decisions, then inspect the returned result. No action replay or automatic recovery after partial input.", false, v.desktopAct)
}

func sameAgentWindow(a, b platform.Window) bool {
	return a.ID == b.ID && a.Process == b.Process && a.Bounds == b.Bounds
}

func (v *Service) agentWindow(ctx context.Context, id string) (w platform.Window, err error) {
	return v.readAgentWindow(ctx, id, v.Desktop.Active)
}

func (v *Service) readAgentWindow(ctx context.Context, id string, read func(context.Context) (platform.Window, error)) (w platform.Window, err error) {
	err = v.withLocalRead(ctx, func() error {
		var e error
		w, e = read(ctx)
		if e == nil && id != "" && w.ID != id {
			e = fmt.Errorf("expected foreground window %s; stop input", id)
		}
		return e
	})
	return
}

func (v *Service) desktopObserve(ctx context.Context, a DesktopObserveArgs) (*mcp.CallToolResult, error) {
	if a.CaptureRegion != nil && !a.CaptureRegion.Valid() {
		return nil, fmt.Errorf("invalid capture_region")
	}
	if a.Mode != "" && a.Mode != "task" && a.Mode != "continuous" {
		return nil, fmt.Errorf("mode must be task or continuous")
	}
	if a.WaitMS != nil && (*a.WaitMS < 0 || *a.WaitMS > 30000) {
		return nil, fmt.Errorf("wait_ms must be 0..30000")
	}
	if a.IntervalMS != 0 && (a.IntervalMS < 250 || a.IntervalMS > 10000) {
		return nil, fmt.Errorf("interval_ms must be 250..10000")
	}
	if a.MinDeliveryMS != 0 && (a.MinDeliveryMS < 250 || a.MinDeliveryMS > 60000) {
		return nil, fmt.Errorf("min_delivery_ms must be 250..60000")
	}
	if a.MaxNodes == 0 {
		a.MaxNodes = 500
	}
	if a.MaxNodes < 1 || a.MaxNodes > 1000 {
		return nil, fmt.Errorf("max_nodes must be 1..1000")
	}
	if err := validateLabels(a.Labels, ""); err != nil {
		return nil, err
	}
	if len(a.Labels) > 0 && !a.IncludeFields {
		return nil, fmt.Errorf("labels requires include_fields=true")
	}
	w, err := v.readAgentWindow(ctx, a.WindowID, v.observationForeground)
	if err != nil {
		return nil, err
	}
	if v.ForegroundCapture {
		// A new window or a resized window cannot reuse the old capture.
		// Always give a fresh, self-contained view for explicit observations.
		v.Observer.Stop()
		a.CaptureRegion, a.Region, a.ID = nil, nil, ""
	}
	region := w.Bounds
	var readyRegion *platform.Rect
	status := v.Observer.Status()
	if a.ID != "" && a.ID != status.ID {
		return nil, fmt.Errorf("unknown observation_id; do not restart an existing stream blindly")
	}
	if status.State == "running" || status.State == "paused" {
		if a.CaptureRegion != nil && *a.CaptureRegion != status.CaptureBounds {
			return nil, fmt.Errorf("capture_region differs from the active observation")
		}
		if a.Mode != "" && a.Mode != status.Mode {
			return nil, fmt.Errorf("existing observation has mode %s; stop it explicitly before changing mode", status.Mode)
		}
		if status.State == "paused" {
			return nil, fmt.Errorf("observation is paused; resume explicitly")
		}
		scope, marker, pinned, _, e := v.Observer.FocusState(status.ID)
		if e != nil {
			return nil, e
		}
		if a.Region == nil && scope != nil && pinned != nil && sameAgentWindow(*pinned, w) {
			region = *scope
			readyRegion = marker
		}
	}
	if a.Region != nil {
		region = *a.Region
	}
	if !w.Bounds.Includes(region) {
		return nil, fmt.Errorf("watch_region outside foreground window")
	}
	if a.Region == nil {
		b := status.CaptureBounds
		if a.CaptureRegion != nil {
			b = *a.CaptureRegion
		} else if status.State != "running" {
			var monitors []platform.Monitor
			err = v.withLocalRead(ctx, func() error { var e error; monitors, e = v.Desktop.Monitors(ctx); return e })
			if err != nil {
				return nil, err
			}
			b, err = platform.Bounds(monitors)
			if err != nil {
				return nil, err
			}
		}
		x, y := max(region.X, b.X), max(region.Y, b.Y)
		region = platform.Rect{X: x, Y: y, Width: min(region.X+region.Width, b.X+b.Width) - x, Height: min(region.Y+region.Height, b.Y+b.Height) - y}
		if !region.Valid() {
			return nil, fmt.Errorf("foreground window outside capture bounds")
		}
	}
	if a.CaptureRegion != nil && !a.CaptureRegion.Includes(region) {
		return nil, fmt.Errorf("watch_region must fit capture_region")
	}
	var out *mcp.CallToolResult
	if status.State != "running" {
		err = v.withLocalRead(ctx, func() error {
			var e error
			options := ObserveStartArgs{Mode: a.Mode, Region: a.CaptureRegion, WindowID: w.ID, WatchRegion: &region, Preview: &a.Preview, IntervalMS: a.IntervalMS, MinDeliveryMS: a.MinDeliveryMS}
			if v.ForegroundCapture {
				options.Region = &region
				options.Mode, options.Preview = "task", ptr(false)
				options.Regions, options.Diagnostics = ptr(false), ptr(false)
				options.ModelMaxWidth, options.StabilityMS = ptr(1280), ptr(120)
				options.IdleIntervalMS = 750
			}
			out, e = v.startObservation(ctx, options)
			return e
		})
	} else {
		previousFocus := status.FocusVersion
		status, err = v.Observer.Focus(status.ID, region, readyRegion, &w)
		if err == nil {
			wait := 0
			if a.WaitMS != nil {
				wait = *a.WaitMS
			}
			if wait < 0 || wait > 30000 {
				return nil, fmt.Errorf("wait_ms must be 0..30000")
			}
			if status.FocusVersion != previousFocus && a.WaitMS == nil {
				wait = 1000
			}
			wait = min(wait, max(0, v.Config.TimeoutMS-250))
			var f *observation.Frame
			after := a.After
			if after > status.Sequence {
				after = 0
			}
			status, f, err = v.Observer.Next(ctx, status.ID, after, time.Duration(wait)*time.Millisecond)
			out = v.observationResult(status, f)
		}
	}
	if err != nil {
		return nil, err
	}
	includeControls := v.Config.ToolProfile != "compact"
	if a.IncludeControls != nil {
		includeControls = *a.IncludeControls
	}
	v.views.mu.Lock()
	previous := v.views.current
	v.views.mu.Unlock()
	result, err := v.attachAgentView(ctx, previous, a.SinceControlsRevision, w, region, a.MaxNodes, includeControls, a.IncludeFields, a.Labels, out)
	if v.ForegroundCapture && err == nil && result != nil && !result.IsError && ctx.Err() == nil {
		// The panel doesn't call window_get_active. The successful action
		// view has already rechecked this exact window after capture.
		v.recovery.confirm(w.ID)
	}
	return result, err
}

func (v *Service) attachAgentView(ctx context.Context, previous *agentView, since string, w platform.Window, region platform.Rect, maxNodes int, includeControls, includeFields bool, labels []string, out *mcp.CallToolResult) (*mcp.CallToolResult, error) {
	viewID, err := opaqueID()
	if err != nil {
		return nil, err
	}
	status := v.Observer.Status()
	view := &agentView{ID: viewID, Window: w, ObservationID: status.ID, FocusVersion: status.FocusVersion, Region: region, Expires: time.Now().Add(time.Minute), Controls: map[string]platform.UIControl{}, MaxNodes: maxNodes, IncludeControls: includeControls}
	view.ObservedSequence = status.Sequence
	meta := out.StructuredContent.(map[string]any)
	if f, ok := meta["frame"].(*observation.Frame); ok && f != nil {
		view.ImageBounds = f.Bounds
		view.ImageWidth = f.Width
		view.ImageHeight = f.Height
		view.ImageSequence = f.Sequence
		view.ClickReference = f.ClickReference
		// Newer pixels can arrive while this image is being prepared for delivery.
		view.ObservedSequence = f.Sequence
	} else if unchanged, ok := meta["changed"].(bool); ok && !unchanged && !out.IsError {
		// An unchanged observation must not discard the coordinate system of the
		// last delivered image. Never carry it across input, attention, or a new
		// unseen frame (for example when delivery is throttled).
		v.views.mu.Lock()
		view.inheritImageCoordinates(v.views.current, status, time.Now())
		v.views.mu.Unlock()
	}
	meta["controls"] = []map[string]any{}
	if !includeControls {
		meta["controls_status"] = map[string]any{"available": false, "reason": "not requested; use include_controls=true to discover controls"}
	} else if _, supported := v.Desktop.(platform.ControlReader); supported {
		raw, e := v.readControls(ctx, w, maxNodes)
		if e != nil {
			meta["controls_status"] = map[string]any{"available": false, "error": e.Error(), "failure": classifyFailure(e)}
		} else {
			view.ObservedControls = raw
			if raw.Context != nil {
				context := *raw.Context
				view.Context = &context
				view.ObservedControls.Context = &context
			}
			view.ObservedControls.Controls = slices.Clone(raw.Controls)
			for i := range view.ObservedControls.Controls {
				if enabled := raw.Controls[i].Enabled; enabled != nil {
					value := *enabled
					view.ObservedControls.Controls[i].Enabled = &value
				}
			}
			view.ControlsAvailable = true
			meta["controls_status"] = map[string]any{"available": true, "truncated": raw.Truncated, "omitted": max(0, len(raw.Controls)-64)}

		}
	} else {
		meta["controls_status"] = map[string]any{"available": false, "reason": "unsupported backend; use visual coordinates"}
	}
	if includeFields {
		if reader, supported := v.Desktop.(platform.UIReader); supported {
			var fields map[string]any
			e := v.withLocalRead(ctx, func() error {
				raw, e := reader.ReadUI(ctx, w, maxNodes)
				if e != nil {
					return e
				}
				if raw.Context != nil {
					if !platform.MatchUIContext(view.Context, raw.Context) {
						return fmt.Errorf("stale native UI context during field snapshot")
					}
					context := *raw.Context
					view.Context = &context
				}
				after, e := v.attentionWindow(ctx, w.ID)
				if e != nil {
					return e
				}
				if !sameAgentWindow(w, after) {
					return fmt.Errorf("window changed during field snapshot")
				}
				fields, e = v.presentUISnapshot(w, raw, "", maxNodes, true, labels)
				return e
			})
			if e != nil {
				meta["fields_status"] = map[string]any{"available": false, "error": e.Error(), "failure": classifyFailure(e)}
			} else {
				meta["fields"] = fields
			}
		} else {
			meta["fields_status"] = map[string]any{"available": false, "reason": "unsupported backend"}
		}
	}
	after, err := v.agentWindow(ctx, w.ID)
	if err != nil {
		return nil, err
	}
	if !sameAgentWindow(w, after) {
		return nil, fmt.Errorf("window changed during unified observation")
	}
	if view.ControlsAvailable {
		raw := view.ObservedControls
		view.ControlsRevision = view.ID
		reuse := previous != nil && since != "" && since == previous.ControlsRevision &&
			time.Now().Before(previous.Expires) && previous.ObservationID == view.ObservationID &&
			previous.FocusVersion == view.FocusVersion && previous.Region == region &&
			sameDiscoveryWindow(previous.Window, after) && previous.MaxNodes == maxNodes &&
			reflect.DeepEqual(previous.Context, view.Context) &&
			reflect.DeepEqual(previous.ObservedControls, view.ObservedControls)
		if reuse {
			view.ControlsRevision = previous.ControlsRevision
			view.Controls = previous.Controls
			delete(meta, "controls")
		}
		meta["controls_revision"] = view.ControlsRevision
		meta["controls_changed"] = !reuse
		if !reuse {
			controls := make([]map[string]any, 0, min(64, len(raw.Controls)))
			for _, c := range raw.Controls[:min(64, len(raw.Controls))] {
				item := map[string]any{"label": c.Label, "role": c.Role, "enabled": c.Enabled, "bounds": c.Bounds}
				if !raw.Truncated && c.Enabled != nil && *c.Enabled && c.Bounds.Valid() && w.Bounds.Includes(c.Bounds) {
					id, e := opaqueID()
					if e != nil {
						return nil, e
					}
					enabled := *c.Enabled
					c.Enabled = &enabled
					view.Controls[id] = c
					item["target_id"] = id
				}
				controls = append(controls, item)
			}
			meta["controls"] = controls
		}
	}
	decorated, err := v.Session.DescribeWindows(ctx, []platform.Window{after})
	if err != nil {
		return nil, err
	}
	meta["window"] = decorated[0]
	view.Window = after
	meta["view"] = map[string]any{"view_id": view.ID, "expires_at": view.Expires.UTC(), "observation_id": view.ObservationID, "watch_region": view.Region, "capture_bounds": status.CaptureBounds, "image_coordinates_available": view.ImageWidth > 0, "atomic_ui_snapshot": false}
	if view.Context != nil {
		meta["view"].(map[string]any)["context_scope"] = view.Context.Kind
	}
	if view.ImageWidth > 0 {
		meta["view"].(map[string]any)["image_sequence"] = view.ImageSequence
	}
	// Keep the agent-facing result lean. Detailed cumulative counters remain in
	// observation_control status/session_status; don't repeat them each decision.
	if observed, ok := meta["observation"].(observation.Status); ok {
		summary := map[string]any{"id": observed.ID, "state": observed.State, "mode": observed.Mode, "sequence": observed.Sequence}
		if observed.PreviewURL != "" {
			summary["preview_url"] = observed.PreviewURL
		}
		meta["observation"] = summary
	}
	if verified, ok := meta["verification"].(verificationReport); ok && verified.Configured {
		delete(meta, "readiness")
	}
	v.views.mu.Lock()
	v.views.current = view
	v.views.mu.Unlock()
	return replaceMetadata(out, meta), nil
}

func (view *agentView) inheritImageCoordinates(previous *agentView, status observation.Status, now time.Time) {
	if previous == nil || !now.Before(previous.Expires) || status.State != "running" ||
		previous.ObservationID != view.ObservationID || previous.FocusVersion != view.FocusVersion ||
		previous.Region != view.Region || !sameAgentWindow(previous.Window, view.Window) ||
		previous.Window.Title != view.Window.Title || previous.ImageSequence == 0 ||
		previous.ImageSequence != status.Sequence || previous.ImageWidth <= 0 || previous.ImageHeight <= 0 {
		return
	}
	view.ImageBounds = previous.ImageBounds
	view.ImageWidth, view.ImageHeight = previous.ImageWidth, previous.ImageHeight
	view.ImageSequence = previous.ImageSequence
}

func replaceMetadata(out *mcp.CallToolResult, meta map[string]any) *mcp.CallToolResult {
	updated := result(meta)
	if len(out.Content) > 1 {
		updated.Content = append(updated.Content, out.Content[1:]...)
	}
	updated.IsError = out.IsError
	return updated
}

func (v *Service) desktopAct(ctx context.Context, a DesktopActArgs) (*mcp.CallToolResult, error) {
	batch := DesktopBatchArgs{Steps: a.Steps, Expect: a.Expect, ReadyWhen: a.ReadyWhen, WaitFor: a.WaitFor, ResultMode: a.ResultMode, Motion: a.Motion, SettleMS: a.SettleMS, WaitMS: a.WaitMS, ImageOnTimeout: a.ImageOnTimeout}
	// Reject static options before reading/focusing a window or touching its view.
	if err := v.prepareBatchOptions(&batch); err != nil {
		return nil, err
	}
	if a.Coordinates == "" {
		a.Coordinates = "desktop"
	}
	if a.Coordinates != "desktop" && a.Coordinates != "image" {
		return nil, fmt.Errorf("coordinates must be desktop or image")
	}
	v.views.mu.Lock()
	view := v.views.current
	batch.reviewEdit = view != nil && v.views.review == view && view.ID == a.ViewID && a.WatchRegion == nil
	v.views.mu.Unlock()
	if view == nil || view.ID != a.ViewID || time.Now().After(view.Expires) {
		return nil, fmt.Errorf("stale, expired or consumed view; call desktop_observe")
	}
	state := v.Observer.Status()
	if state.State != "running" || state.ID != view.ObservationID || state.FocusVersion != view.FocusVersion {
		return nil, fmt.Errorf("stale view: observation or attention changed")
	}
	region := view.Region
	if a.WatchRegion != nil {
		if !view.Window.Bounds.Includes(*a.WatchRegion) || !state.CaptureBounds.Includes(*a.WatchRegion) {
			return nil, fmt.Errorf("watch_region outside pinned window or capture bounds")
		}
		region = *a.WatchRegion
	}
	active, err := v.agentWindow(ctx, "")
	if err != nil {
		return nil, err
	}
	refocused := false
	if active.ID != view.Window.ID {
		if a.Refocus != nil && !*a.Refocus {
			return nil, fmt.Errorf("expected foreground window %s; no input posted", view.Window.ID)
		}
		// One separately authorized focus before batch input, never an input retry.
		v.views.mu.Lock()
		if view.FocusAttempted {
			v.views.mu.Unlock()
			return nil, fmt.Errorf("foreground focus already attempted for this view; stop and wait for an external window change")
		}
		view.FocusAttempted = true
		v.views.mu.Unlock()
		refocused = true
		if _, err = v.action(ctx, platform.Action{Tool: "window_focus", WindowID: view.Window.ID}); err != nil {
			return nil, err
		}
		active, err = v.agentWindow(ctx, view.Window.ID)
		if err != nil {
			return nil, err
		}
	}
	if !sameAgentWindow(active, view.Window) {
		return nil, fmt.Errorf("stale view window geometry or process; call desktop_observe")
	}
	if active.Title != view.Window.Title {
		return nil, fmt.Errorf("stale view: window title changed; call desktop_observe")
	}
	usesCoordinates := false
	for _, s := range a.Steps {
		if (s.Action == "click" || s.Action == "move") && s.TargetID == "" && s.Target == nil {
			usesCoordinates = true
		}
	}
	// Defer only a single immediate panel click to the native-pixel check.
	// Never carry this exception across window changes, delays or other input.
	batch.checkClick = v.ForegroundCapture && !refocused && usesCoordinates && len(a.Steps) == 1 &&
		a.Steps[0].Action == "click" && a.Steps[0].DelayBeforeMS == 0 &&
		view.ClickReference != nil && view.ImageSequence != 0 && view.ImageSequence == view.ObservedSequence &&
		view.Region == state.CaptureBounds && region == view.Region && state.WatchWindowID == view.Window.ID
	if usesCoordinates && !batch.checkClick && state.Sequence != view.ObservedSequence {
		return nil, fmt.Errorf("stale view: significant visual state changed before coordinate input")
	}
	if v.ForegroundCapture && usesCoordinates && view.ImageBounds != view.Region && a.Coordinates != "image" {
		return nil, fmt.Errorf("a detail view requires coordinates=image or a new full desktop_observe")
	}
	steps := append([]DesktopStep(nil), a.Steps...)
	refs := map[int]platform.UIControl{}
	var raw platform.ControlSnapshot
	needControls := false
	for _, s := range steps {
		if s.TargetID != "" || s.Target != nil {
			needControls = true
		}
	}
	if needControls {
		raw, err = v.readControls(ctx, active, view.MaxNodes)
		if err != nil {
			return nil, err
		}
		if raw.Truncated {
			return nil, fmt.Errorf("stale control reference: current tree incomplete")
		}
	}
	for i := range steps {
		s := &steps[i]
		s.expectedContext = view.Context
		if s.TargetID != "" || s.Target != nil {
			if (s.Action != "click" && s.Action != "move") || s.X != 0 || s.Y != 0 {
				return nil, fmt.Errorf("target_id requires click/move without x/y")
			}
			var target platform.UIControl
			if s.Target != nil {
				if !view.ControlsAvailable {
					return nil, fmt.Errorf("control metadata unavailable in view; call desktop_observe with include_controls=true")
				}
				var index int
				target, index, err = v.selectControl(view.ObservedControls, *s.Target, view.Window)
				if err != nil {
					return nil, err
				}
				if index >= 64 {
					return nil, fmt.Errorf("target not delivered in this view; inspect a smaller control tree")
				}
				current, _, e := v.selectControl(raw, *s.Target, active)
				if e != nil {
					return nil, e
				}
				if !sameControl(target, current) {
					return nil, fmt.Errorf("stale target: semantic control moved or changed")
				}
			} else {
				var ok bool
				target, ok = view.Controls[s.TargetID]
				if !ok {
					return nil, fmt.Errorf("stale or unknown target_id")
				}
			}
			matches := 0
			for _, c := range raw.Controls {
				if sameControl(target, c) {
					matches++
				}
			}
			if matches != 1 {
				return nil, fmt.Errorf("stale or ambiguous target: matched %d current controls", matches)
			}
			refs[i] = target
			s.expectedControl = &target
			s.uniqueSelector = s.Target != nil
			s.labelOnlySelector = s.Target != nil && s.Target.Role == ""
			s.X = target.Bounds.X + target.Bounds.Width/2
			s.Y = target.Bounds.Y + target.Bounds.Height/2
			s.TargetID = ""
			s.Target = nil
		} else if a.Coordinates == "image" && (s.Action == "click" || s.Action == "move") {
			if view.ImageWidth == 0 || s.X < 0 || s.Y < 0 || s.X >= view.ImageWidth || s.Y >= view.ImageHeight {
				return nil, fmt.Errorf("image coordinates outside the image returned in this view")
			}
			s.X = view.ImageBounds.X + s.X*view.ImageBounds.Width/view.ImageWidth
			s.Y = view.ImageBounds.Y + s.Y*view.ImageBounds.Height/view.ImageHeight
		}
	}
	batch.ID, batch.WindowID, batch.WatchRegion, batch.Steps = view.ObservationID, view.Window.ID, &region, steps
	consumed := false
	out, err := v.runDesktopBatch(ctx, batch, func(ctx context.Context, index int) error {
		target, ok := refs[index]
		if ok {
			current, e := v.readControls(ctx, view.Window, view.MaxNodes)
			if e != nil {
				return e
			}
			if current.Truncated {
				return fmt.Errorf("stale control: current tree incomplete before step %d", index+1)
			}
			if !platform.MatchUIContext(view.Context, current.Context) {
				return fmt.Errorf("stale native UI context before step %d", index+1)
			}
			if selector := a.Steps[index].Target; selector != nil {
				selected, _, e := v.selectControl(current, *selector, view.Window)
				if e != nil {
					return e
				}
				if !sameControl(target, selected) {
					return fmt.Errorf("stale semantic target before step %d", index+1)
				}
			}
			count := 0
			for _, c := range current.Controls {
				if sameControl(target, c) {
					count++
				}
			}
			if count != 1 {
				return fmt.Errorf("stale control before step %d: matched %d", index+1, count)
			}
		}
		// Batch preflight (including argument and expectation validation) has
		// succeeded. Consume immediately before the first input attempt. Never
		// restore after that point, even on a timeout or partial delivery.
		if !consumed {
			current, e := v.agentWindow(ctx, view.Window.ID)
			if e != nil {
				return e
			}
			if !sameAgentWindow(current, view.Window) {
				return fmt.Errorf("stale view: window geometry or process changed before first input")
			}
			if current.Title != view.Window.Title {
				return fmt.Errorf("stale view: title changed before first input")
			}
			// A requested focus-region change creates its own new baseline. Do
			// not mistake that for an external change under the original scope.
			if batch.checkClick {
				matches, err := v.Observer.ClickMatches(view.ObservationID, view.FocusVersion, view.ClickReference, steps[0].X, steps[0].Y)
				if err != nil {
					return err
				}
				if !matches {
					return errClickTargetChanged
				}
			} else if now := v.Observer.Status(); usesCoordinates && now.FocusVersion == view.FocusVersion && now.Sequence != view.ObservedSequence {
				return fmt.Errorf("stale view: visual state changed during preflight")
			}
			v.views.mu.Lock()
			if v.views.current != view || time.Now().After(view.Expires) {
				v.views.mu.Unlock()
				return fmt.Errorf("stale or replaced view")
			}
			v.views.current = nil
			consumed = true
			v.views.mu.Unlock()
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	meta := out.StructuredContent.(map[string]any)
	interaction, _ := meta["interaction"].(observation.ActionWaitResult)
	if batch.checkClick && interaction.Stage == "click_target_changed" {
		// A rejected image is not reusable, even if a later frame looks
		// like the original. No native input was attempted.
		v.views.mu.Lock()
		if v.views.current == view {
			v.views.current = nil
			consumed = true
		}
		v.views.mu.Unlock()
	}
	meta["view_consumed"] = consumed
	meta["preflight_refocus_attempted"] = refocused
	if verified, ok := meta["verification"].(verificationReport); ok && verified.Configured && verified.Matched && !out.IsError {
		for _, step := range a.Steps {
			if step.Target != nil {
				v.recordLocator(view.Window, view.ObservedControls, *step.Target)
			}
		}
	}
	out = replaceMetadata(out, meta)
	if !out.IsError && interaction.Posted && !interaction.TimedOut && !interaction.NeedsReview {
		refreshed, e := v.attachAgentView(ctx, view, a.SinceControlsRevision, view.Window, region, view.MaxNodes, view.IncludeControls, false, nil, out)
		if e == nil {
			return refreshed, nil
		}
		// Input already posted: preserve its report, discard an unconfirmed image,
		// and never turn a result-observation failure into a replayable preflight.
		meta["error"] = e.Error()
		meta["failure"] = classifyFailure(e)
		delete(meta, "frame")
		meta["changed"] = false
		meta["continuation"] = actionContinuation(interaction, false, e)
		failed := result(meta)
		failed.IsError = true
		return failed, nil
	}
	return out, nil
}
