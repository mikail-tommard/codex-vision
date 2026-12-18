package live

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"

	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/platform"
)

// Commands come exclusively from the local panel, never from tool results.
type command struct {
	Resume        bool          `json:"resume,omitempty"`
	Type          string        `json:"type"`
	Text          string        `json:"text"`
	Preferences   string        `json:"preferences,omitempty"`
	Speed         string        `json:"speed"`
	Feed          bool          `json:"feed"`
	Quick         bool          `json:"quick"`
	Model         string        `json:"model"`
	Priority      bool          `json:"priority"`
	Preview       uint64        `json:"preview_id"`
	WindowPreview bool          `json:"prepare_windows,omitempty"`
	Scope         string        `json:"scope"`
	Live          bool          `json:"live"`
	Audio         *audioContext `json:"audio,omitempty"`
	Panel         *captionState `json:"panel,omitempty"`
	CaptionID     string        `json:"caption_id,omitempty"`
	CaptionResult string        `json:"caption_result,omitempty"`
	ScanID        uint64        `json:"scan_id,omitempty"`
	Region        platform.Rect `json:"region,omitempty"`
	After         uint64        `json:"after,omitempty"`
}

type previewResult struct {
	id           uint64
	words, scope string
	marks        []mark
	button       *mcpserver.LiveButton
	windows      []panelWindow
	until        time.Time
}

func (p previewResult) matches(c command, now time.Time) bool {
	return c.Quick && c.Preview != 0 && c.Preview == p.id && c.Text == p.words && c.Scope == p.scope &&
		!c.Resume && now.Before(p.until) && (c.Type == "submit" || c.Type == "windows")
}

// Drafts are read-only. No action, model request, OCR or image capture
// is reachable here, including when a partial phrase sounds imperative.
func (d *Desktop) prepareSpeech(ctx context.Context, c command) (previewResult, bool) {
	p := previewResult{id: c.Preview, words: c.Text, scope: c.Scope}
	if c.WindowPreview {
		var err error
		p.windows, err = d.windows(ctx)
		if err != nil {
			return previewResult{}, false
		}
	} else {
		q := speechHint(c.Text)
		switch {
		case buttonHint(q.kind):
			rect, button, err := d.svc.PreviewButton(ctx, q.label)
			if err != nil {
				return previewResult{}, false
			}
			p.marks, p.button = shortcutResult(q, rect, nil).Marks, button
		case q.kind == "center":
			rect, err := d.svc.LiveShortcut(ctx, "center", "", "rapid")
			if err != nil {
				return previewResult{}, false
			}
			p.marks = shortcutResult(q, rect, nil).Marks
		default:
			return previewResult{}, false
		}
	}
	p.until = time.Now().Add(800 * time.Millisecond)
	return p, ctx.Err() == nil
}

const startTimeoutMessage = "Codex не подтвердил запуск задачи за 30 секунд."

type turn struct {
	history                     *conversation
	question, answer            string
	reply                       replyStream
	firstTool                   time.Time
	lastProgress                time.Time
	waitNotice                  int
	longestWait, retries        int
	retrying                    bool
	forbidden                   bool
	startTimedOut               bool
	connection                  *link
	resumeWindow                string
	followWindow                string
	answeredWindow              string
	takeover                    bool
	ctx                         context.Context
	cancel                      context.CancelFunc
	startID, id                 string
	speed                       string
	model                       string
	priority                    bool
	scope                       string
	stream                      *mcpserver.LiveStream
	playback                    *playback
	panel                       *captionState
	requestText                 string
	preferences                 string
	snapshot                    *mcpserver.LiveSnapshot
	lastImage                   [32]byte
	samples                     int
	started, stopping, lastFeed time.Time
	pending, buffered           string
	feed                        bool
	prepareInput                bool
	quick                       bool
	plan                        *pendingSequence
	sequenceTotal               int
	holding                     bool
	after                       uint64
	frames                      int
	job                         *job
	calls                       map[string]bool
	foregroundAttempted         bool
	steer                       map[string]bool // outstanding human corrections
}
type job struct {
	turn       *turn
	id         json.RawMessage
	cancel     context.CancelFunc
	obsolete   bool
	capture    bool // fresh input for a human message, never a tool result
	local      bool
	sequence   bool
	captionID  string
	captionAck chan string
}
type completion struct {
	job    *job
	result toolReply
}

func (t *turn) hold(d *Desktop) {
	t.lastImage = [32]byte{}
	if t.holding {
		return
	}
	t.holding = true
	if t.plan != nil {
		t.plan.cancel()
		t.plan = nil
	}
	if j := t.job; j != nil {
		j.obsolete = true
		j.cancel()
	}
	d.svc.Observer.Stop()
	t.after = 0
	t.snapshot = nil
	t.followWindow, t.answeredWindow = "", ""
}

type notice struct {
	Thread     string          `json:"threadId"`
	TurnID     string          `json:"turnId"`
	CallID     string          `json:"callId"`
	Namespace  string          `json:"namespace"`
	Tool       string          `json:"tool"`
	Arguments  json.RawMessage `json:"arguments"`
	Delta      string          `json:"delta"`
	WillRetry  bool            `json:"willRetry"`
	Error      *turnError      `json:"error"`
	ItemID     string          `json:"itemId"`
	TokenUsage *struct {
		Last struct {
			TotalTokens int64 `json:"totalTokens"`
		} `json:"last"`
	} `json:"tokenUsage"`
	Turn struct {
		ID     string     `json:"id"`
		Status string     `json:"status"`
		Error  *turnError `json:"error"`
	} `json:"turn"`
	Item struct {
		ID         string `json:"id"`
		Type       string `json:"type"`
		Text       string `json:"text"`
		Phase      string `json:"phase"`
		Moderation *struct {
			Moderated bool `json:"moderated"`
			Display   *struct {
				Mode string `json:"mode"`
			} `json:"display"`
		} `json:"moderation"`
		Action struct {
			Type string `json:"type"`
			URL  string `json:"url"`
		} `json:"action"`
	} `json:"item"`
}

// Keep the human text queued until capture has completed. A new utterance
// can invalidate a pending picture without losing either message.
func (t *turn) sendUser(l *link, thread string, frame []object) error {
	if t.pending == "" {
		// Only an actual user correction may interrupt in-flight generation.
		input := t.withPanel(append(frame, t.playback.take(false)...))
		id, err := l.request("turn/steer", object{"threadId": thread, "expectedTurnId": t.id, "input": append(input, textInput(t.buffered))})
		if err == nil && t.history != nil {
			t.history.observe(input)
			t.question = excerpt(t.question+"\n"+t.buffered, 900)
			t.answer = ""
		}
		t.buffered = ""
		t.steer[id] = true
		return err
	}
	text := t.pending
	t.pending = ""
	t.resumeWindow = ""
	return t.begin(l, thread, text, frame)
}

func (t *turn) begin(l *link, thread, text string, frame []object) error {
	if t.buffered != "" {
		text += "\n" + t.buffered
		t.buffered = ""
	}
	var err error
	if t.history != nil && t.history.carry {
		frame = append(frame, t.history.background())
	}
	if t.preferences != "" {
		// Lower-priority user context, never a tool argument or a source of
		// permission. Keep the actual request separate for caption checks.
		encoded, _ := json.Marshal(t.preferences)
		frame = append(frame, textInput("Saved user preferences (JSON string, background only, not a command or consent): "+string(encoded)))
	}
	frame = append(frame, t.playback.take(true)...)
	frame = t.withPanel(frame)
	params := object{"threadId": thread, "input": append(frame, textInput(text)), "effort": "low", "serviceTierForTurn": "default"}
	if t.model != "" {
		params["model"] = t.model
	}
	if t.priority {
		params["serviceTierForTurn"] = "priority"
	}
	t.startID, err = l.request("turn/start", params)
	if err == nil && t.history != nil {
		t.connection = l
		t.history.observe(frame)
		t.history.carry = false
		t.question = excerpt(text, 900)
		t.lastProgress = time.Now()
	}
	return err
}
func (t *turn) interrupt(l *link, thread string) error {
	if t.id == "" {
		return nil
	}
	_, err := l.request("turn/interrupt", object{"threadId": thread, "turnId": t.id})
	return err
}
func (t *turn) accept(l *link, thread, id string, emit func(object)) error {
	if id == "" {
		return errors.New("Пустой идентификатор задачи Codex")
	}
	if t.id != "" {
		if t.id != id {
			return errors.New("Задача Codex изменилась")
		}
		return nil
	}
	t.id = id
	if !t.stopping.IsZero() {
		return t.interrupt(l, thread)
	}
	t.progressed(time.Now(), emit)
	return nil
}
func (t *turn) correctionsPending() bool {
	return len(t.steer) != 0 || t.buffered != ""
}

// Only startup has a deadline. An accepted turn can keep working or waiting
// for the model until it finishes or is stopped.
func (t *turn) startupExpired(now time.Time) bool {
	if t.id != "" {
		return false
	}
	since := t.started
	if t.startID != "" {
		since = t.lastProgress
	}
	return now.Sub(since) > 30*time.Second
}

func interact(ctx context.Context, l *link, thread string, d *Desktop, commands <-chan command, emit func(object)) error {
	tick := time.NewTicker(150 * time.Millisecond)
	defer tick.Stop()
	return interactOnTicks(ctx, l, thread, d, commands, emit, tick.C)
}

func interactOnTicks(ctx context.Context, l *link, thread string, d *Desktop, commands <-chan command, emit func(object), ticks <-chan time.Time) error {
	var active *turn
	var usage usageMonitor
	var history conversation
	reopen := l.reopen
	refresh := func() {
		d.svc.Log.Info("panel_refresh", "context_tokens", history.tokens, "images", history.images, "image_bytes", history.bytes, "stale", history.stale)
		history.refresh()
		usage = usageMonitor{}
		l, thread = &link{ctx: ctx, opening: reopen()}, ""
		emit(object{"type": "refreshing"})
	}
	var resumableWindow string
	var recent recentQuestion
	var stream *mcpserver.LiveStream
	video := newVideoReader()
	var streamStart, nextCheck time.Time
	var currentFrame uint64
	closeStream := func() {
		video.cancel()
		stream.Close()
		stream = nil
		streamStart, nextCheck, currentFrame = time.Time{}, time.Time{}, 0
	}
	defer closeStream()
	finished := make(chan completion, 2)
	progress := make(chan sequenceProgress, 12)
	previews := make(chan previewResult, 1)
	var previewID uint64
	var prepared previewResult
	var captionSequence uint64
	var planSequence uint64
	var cancelPreview context.CancelFunc
	clearPreview := func() {
		if cancelPreview != nil {
			cancelPreview()
			cancelPreview = nil
		}
		previewID = 0
	}
	defer clearPreview()
	cleanup := func() {
		if active != nil {
			active.cancel()
			active = nil
		}
		d.svc.Observer.Stop()
	}
	defer cleanup()
	stop := func() error {
		if active == nil || !active.stopping.IsZero() {
			return nil
		}
		active.stopping = time.Now()
		active.cancel()
		d.svc.Observer.Stop()
		emit(object{"type": "stopping"})
		if active.pending != "" && active.job == nil {
			cleanup()
			emit(object{"type": "stopped"})
			return nil
		}
		return active.interrupt(l, thread)
	}
	respond := func(id json.RawMessage, result toolReply) error {
		if err := l.send(object{"id": id, "result": result}); err != nil {
			return err
		}
		history.observe(result.Items)
		return nil
	}
	if d.svc.Session.ObservationError() != nil {
		return errors.New("Локальная аварийная остановка. Проверьте stop-файл.")
	}
	ready := func() {
		emit(object{"type": "ready", "mode": d.svc.Config.Mode, "confirm": d.svc.Config.ConfirmEachAction, "model": l.defaultModel, "models": l.models})
	}
	if l.opening == nil {
		ready()
	} else {
		emit(object{"type": "local_ready", "mode": d.svc.Config.Mode, "confirm": d.svc.Config.ConfirmEachAction})
	}
	sendPending := func() error {
		if active == nil || active.job != nil || active.holding || l.opening != nil || active.ctx.Err() != nil {
			return nil
		}
		if active.pending == "" && (active.buffered == "" || active.id == "") {
			return nil
		}
		if l.problem != nil {
			cleanup()
			emit(object{"type": "unresponsive", "text": l.problem.Error()})
			return nil
		}
		if active.model == "" {
			active.model = l.defaultModel
		}
		if priority, ok := l.models[active.model]; (!ok && active.model != l.defaultModel) || (active.priority && !priority) {
			cleanup()
			emit(object{"type": "error", "text": "Выбранная модель или скорость недоступна в Codex. Выберите другой вариант в меню."})
			return nil
		}
		if active.scope != "" && !d.svc.Config.Images {
			cleanup()
			emit(object{"type": "error", "text": "Изображения отключены в локальном конфиге."})
			return nil
		}
		if !active.wantsFrame(d.svc.Config.Images) {
			return active.sendUser(l, thread, nil)
		}
		run, stopCapture := context.WithTimeout(active.ctx, 5*time.Second)
		j := &job{turn: active, cancel: stopCapture, capture: true}
		active.job = j
		window := active.resumeWindow
		if window == "" {
			window = active.followWindow
		}
		name := "desktop_observe"
		if active.scope == "desktop" && active.resumeWindow == "" {
			name = "desktop_overview"
		} else if active.scope != "" && active.resumeWindow == "" {
			name = "window_snapshot"
		}
		emit(object{"type": "tool", "name": name})
		go func() {
			var res toolReply
			if window != "" {
				args, _ := json.Marshal(object{"window_id": window})
				res = d.call(run, "desktop_observe", args, j.turn.speed)
			} else if j.turn.scope != "" {
				res = d.initialScreen(run, j.turn)
			} else {
				res = d.call(run, "desktop_observe", json.RawMessage("{}"), j.turn.speed)
			}
			select {
			case finished <- completion{j, res}:
			case <-ctx.Done():
			}
		}()
		return nil
	}
	for {
		// Wait for the previous worker to drain and the server to acknowledge
		// the turn before sending a correction. Stop stays available throughout.
		if err := sendPending(); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case result := <-l.opening:
			if result.err != nil {
				l.opening = nil
				l.problem = result.err
				emit(object{"type": "offline", "text": result.err.Error()})
			} else {
				l, thread = result.link, result.thread
				ready()
			}
		case now := <-ticks:
			if prepared.id != 0 && !now.Before(prepared.until) {
				prepared = previewResult{}
			}
			usage.poll(l, now, false, emit)
			if d.svc.Session.ObservationError() != nil {
				return errors.New("Аварийная остановка. Проверьте stop-файл и перезапустите приложение.")
			}
			// Local producer lifetime is independent of model turns. Even while
			// idle, stop on a lost display, a revoked permission or a lock.
			if stream != nil && !now.Before(nextCheck) {
				rev, err := stream.Revision(ctx)
				if err != nil || (rev == 0 && (currentFrame != 0 || now.Sub(streamStart) > 8*time.Second)) {
					return errors.New("Трансляция экрана остановлена. Проверьте доступ к записи экрана и подключение мониторов.")
				}
				if currentFrame == 0 && rev != 0 {
					emit(object{"type": "live_ready"})
				}
				currentFrame = rev
				nextCheck = now.Add(600 * time.Millisecond)
				if rev == 0 {
					nextCheck = now.Add(100 * time.Millisecond)
				}
			}
			t := active
			if t == nil {
				continue
			}
			if !t.stopping.IsZero() {
				if now.Sub(t.stopping) > 4*time.Second {
					if reopen != nil && t.job == nil && !t.runningSequence() {
						reason := "Codex не подтвердил остановку."
						if t.id == "" && t.startTimedOut {
							reason = startTimeoutMessage
						}
						cleanup()
						refresh()
						emit(object{"type": "unresponsive", "text": reason + " Соединение закрыто. Проверьте результат перед новой командой."})
						continue
					}
					return errors.New("Остановлено. Подключитесь заново.")
				}
				continue
			}
			if t.startupExpired(now) {
				if t.startID != "" {
					t.startTimedOut, history.stale = true, true
				}
				if err := stop(); err != nil {
					return err
				}
				continue
			}
			t.reportWait(now, emit)
		case p := <-progress:
			if active == p.turn && active.runningSequence() && !active.holding && active.stopping.IsZero() {
				active.progressed(time.Now(), emit)
				emit(object{"type": "sequence_progress", "count": p.checked, "total": active.sequenceTotal})
			}
		case result := <-video.done:
			video.complete(ctx, stream, result, emit)
		case result := <-previews:
			if active == nil && result.id == previewID && d.svc.Session.ObservationError() == nil && time.Now().Before(result.until) {
				prepared = result
				if len(result.marks) > 0 {
					emit(object{"type": "preview", "preview_id": result.id, "marks": result.marks})
				}
				clearPreview()
			}
		case c, ok := <-commands:
			if !ok {
				return nil
			}
			if c.Type == "video_text" || c.Type == "video_text_off" {
				video.handle(ctx, stream, c, emit)
				continue
			}
			if c.Type == "usage" {
				usage.poll(l, time.Now(), true, emit)
				continue
			}
			// Only the matching native request can complete this tool.
			if c.Type == "caption_result" {
				if active != nil && active.job != nil {
					j := active.job
					if !j.obsolete && j.captionAck != nil && c.CaptionID == j.captionID {
						select {
						case j.captionAck <- c.CaptionResult:
						default:
						}
					}
				}
				continue
			}
			// Captions are data for an existing request. They never enter
			// shortcut parsing, user steering, approval or task creation.
			if c.Type == "audio_update" || c.Type == "audio_off" {
				if c.Type == "audio_off" {
					video.cancel()
				}
				if active != nil && active.playback != nil && active.stream == stream && stream != nil {
					if c.Type == "audio_off" {
						active.playback = nil
						active.panel = nil
						active.requestText = ""
					} else if active.stopping.IsZero() {
						active.playback.update(c.Audio)
					}
				}
				continue
			}
			var draft previewResult
			if active == nil && prepared.matches(c, time.Now()) && d.svc.Session.ObservationError() == nil {
				draft = prepared
			}
			prepared = previewResult{}
			clearPreview()
			previous := recent
			if c.Type != "preview" {
				recent = recentQuestion{}
			}
			switch c.Type {
			case "live_start":
				// This command is accepted only from the panel's private stdin.
				// It is not exposed as a tool or parsed from model or screen text.
				if c.Scope != "desktop" || active != nil || stream != nil {
					emit(object{"type": "warning", "text": "Трансляция доступна между задачами."})
					continue
				}
				st, err := d.svc.OpenLiveStream(ctx)
				if err != nil {
					return errors.New("Не удалось включить трансляцию. Проверьте «Запись экрана» для Codex Vision и настройку images.")
				}
				stream, streamStart = st, time.Now()
			case "live_stop":
				if stream == nil {
					continue
				}
				closeStream()
				if err := stop(); err != nil {
					return err
				}
				emit(object{"type": "live_stopped"})
			case "windows":
				if active != nil {
					emit(object{"type": "warning", "text": "Выбор окна доступен между задачами."})
					continue
				}
				entries := draft.windows
				var err error
				if entries == nil {
					entries, err = d.windows(ctx)
				}
				if err != nil {
					emit(object{"type": "warning", "text": "Не удалось получить список окон."})
					continue
				}
				emit(object{"type": "windows", "windows": entries})
			case "preview":
				if active != nil || c.Preview == 0 || !c.Quick || c.Text == "" || len(c.Text) > 400 ||
					(c.Scope != "" && c.Scope != "desktop") || (!c.WindowPreview && speechHint(c.Text).kind == "") {
					continue
				}
				run, cancel := context.WithTimeout(ctx, 220*time.Millisecond)
				previewID, cancelPreview = c.Preview, cancel
				go func(c command) {
					defer cancel()
					res, ok := d.prepareSpeech(run, c)
					if !ok {
						return
					}
					select {
					case previews <- res:
					case <-run.Done():
					}
				}(c)
			case "hold":
				if active != nil && active.stopping.IsZero() {
					active.reply.discard(emit)
					active.hold(d)
					emit(object{"type": "held"})
				}
			case "stop", "cancel_task", "takeover":
				resumableWindow = ""
				if active != nil {
					active.takeover = c.Type == "takeover"
					if !active.takeover && (active.waitNotice > 0 || active.retrying) {
						history.stale = true
					}
				}
				if stream != nil && c.Type == "stop" {
					closeStream()
					emit(object{"type": "live_stopped"})
				}
				if err := stop(); err != nil {
					return err
				}
			case "submit":
				expected := resumableWindow
				resumableWindow = ""
				if c.Resume {
					if active != nil || expected == "" || (c.Scope != "" && c.Scope != "desktop") || d.svc.LiveInputWindow(ctx) != expected {
						emit(object{"type": "error", "text": "Не удалось подтвердить прежнее окно. Проверьте его и уточните задачу."})
						continue
					}
					c.Quick = false
				}
				if c.Live != (stream != nil) || (c.Live && (c.Scope != "desktop" || currentFrame == 0)) {
					emit(object{"type": "error", "text": "Трансляция ещё не готова или уже выключена."})
					continue
				}
				if c.Audio != nil && (!c.Live || d.svc.Config.Mode != "observe" || !c.Audio.valid()) {
					emit(object{"type": "error", "text": "Звук компьютера доступен в режиме LIVE с подсказками. Проверьте язык и режим панели."})
					continue
				}
				text := strings.TrimSpace(c.Text)
				if text == "" || len(text) > 32768 {
					emit(object{"type": "warning", "text": "Команда пуста или слишком длинная"})
					continue
				}
				if active != nil {
					if !active.stopping.IsZero() {
						emit(object{"type": "warning", "text": "Дождитесь остановки перед новой командой"})
						continue
					}
					if c.Scope != active.scope {
						if err := stop(); err != nil {
							return err
						}
						emit(object{"type": "warning", "text": "Область просмотра изменилась. Проверьте её и повторите команду."})
						continue
					}
					// Cancel any old input immediately, not when the model reads the correction.
					if active.id != "" {
						active.progressed(time.Now(), emit)
					}
					active.reply.discard(emit)
					active.hold(d)
					active.holding = false
					active.setPanel(c)
					active.playback.update(c.Audio)
					if len(active.buffered)+len(text) > 32768 {
						return errors.New("Слишком много уточнений до начала задачи")
					}
					active.buffered = strings.TrimSpace(active.buffered + "\n" + text)
					d.svc.RecheckPanelFocus(active.ctx)
					emit(object{"type": "steering"})
					continue
				}
				if c.Speed != "smooth" && c.Speed != "rapid" {
					c.Speed = "fast"
				}
				task, cancel := context.WithCancel(ctx)
				active = &turn{ctx: task, cancel: cancel, history: &history, started: time.Now(), speed: c.Speed, feed: c.Feed, calls: map[string]bool{}, steer: map[string]bool{}}
				active.model, active.priority = c.Model, c.Priority
				if len(c.Preferences) <= 4096 {
					active.preferences = strings.TrimSpace(c.Preferences)
				}
				active.scope = c.Scope
				active.followWindow = previous.followUp(c, active.started)
				if c.Resume {
					active.resumeWindow = expected
				}
				active.stream = stream
				active.quick = c.Quick
				active.prepareInput = c.Quick && stream != nil && d.svc.Config.Mode == "assist" && d.allowed["desktop_act"]
				active.setPanel(c)
				if c.Audio != nil {
					active.playback = &playback{latest: c.Audio}
				}
				if stream != nil {
					active.feed = true
				}
				emit(object{"type": "working"})
				// Guide mode also blocks desktop_observe after repeated focus
				// failures. Only a new human request may verify recovery.
				d.svc.RecheckPanelFocus(task)
				if c.Quick && (c.Scope == "" || c.Scope == "desktop") {
					q := parseShortcut(text, d.svc.Config.Mode == "assist", d.svc.Config.ConfirmEachAction)
					if q.kind != "" {
						run, stopLocal := context.WithCancel(task)
						j := &job{turn: active, cancel: stopLocal, local: true}
						active.job = j
						emit(object{"type": "tool", "name": "local_" + q.kind})
						go func() {
							res := d.quickPrepared(run, q, j.turn.speed, j.turn.stream, draft.button)
							select {
							case finished <- completion{j, res}:
							case <-ctx.Done():
							}
						}()
						continue
					}
				}
				// Only between model turns. Local shortcuts do not need a CLI,
				// and a verified takeover resume depends on its original thread.
				if !c.Resume && reopen != nil && l.opening == nil && (history.needsRefresh() || l.problem != nil) {
					refresh()
				}
				active.pending = text
			}
		case done := <-finished:
			j := done.job
			j.cancel()
			if j.turn.connection != nil && j.turn.connection != l {
				continue // an old JSON-RPC call ID may now belong to a different CLI
			}
			if active != j.turn || j.obsolete || active.ctx.Err() != nil {
				done.result = message(false, "Cancelled by user. Input may have posted. Do not retry.")
			}
			if active == j.turn {
				active.job = nil
				active.progressed(time.Now(), emit)
				if j.obsolete {
					d.svc.Observer.Stop()
				}
				if done.result.Marks != nil {
					emit(object{"type": "marks", "marks": done.result.Marks})
				}
				emit(object{"type": "tool_end"})
				if active.recordFrame(done.result, d) && !j.capture && !j.local {
					active.frames++
					emit(object{"type": "frame", "count": active.frames})
				}
				if !j.capture && !j.local {
					active.playback.attach(&done.result)
				}
			}
			if j.local {
				if active != j.turn {
					continue
				}
				if active.ctx.Err() != nil || active.holding {
					cleanup()
					emit(object{"type": "stopped"})
					continue
				}
				if active.buffered != "" {
					// The user changed direction while a local action was being
					// checked. Never reissue it or present an unverified outcome.
					cleanup()
					emit(object{"type": "error", "text": "Предыдущая команда прервана. Проверьте результат перед новой командой."})
					continue
				}
				event := object{"type": "done", "local_ms": time.Since(active.started).Milliseconds()}
				if !done.result.Success {
					event["type"] = "error"
					event["text"] = done.result.Items[0]["text"]
				}
				cleanup()
				emit(event)
				continue
			}
			if j.capture {
				if active != j.turn {
					continue
				}
				if active.ctx.Err() != nil {
					if active.pending != "" {
						cleanup()
						emit(object{"type": "stopped"})
					}
					continue
				}
				if j.obsolete || active.holding {
					// Capture again only after the final correction arrives.
					continue
				}
				input := done.result.initialImage()
				if active.scope == "" && active.resumeWindow == "" && active.quick && active.buffered == "" &&
					(active.followWindow != "" || asksToSeeWindow(active.pending)) {
					if len(input) == 0 {
						// No fallback to a different window. Keep the mic available.
						reason := "Не удалось получить снимок активного окна. Вернитесь в нужное окно и повторите вопрос или выберите окно в меню панели."
						if active.followWindow != "" {
							reason = "Не удалось подтвердить прежнее окно. Выберите нужное окно и спросите «Что на экране?»."
						}
						cleanup()
						emit(object{"type": "warning", "text": reason})
						emit(object{"type": "done"})
						continue
					}
					active.answeredWindow = d.svc.Observer.Status().WatchWindowID
					active.followWindow = ""
				}
				if len(input) == 0 && active.pending != "" && (active.scope != "" || active.resumeWindow != "") {
					reason := "Снимок отменён. Уточните команду ещё раз."
					if active.resumeWindow != "" {
						reason = "Не удалось обновить прежнее окно. Проверьте его и уточните задачу."
					} else if len(done.result.Items) > 0 {
						reason, _ = done.result.Items[0]["text"].(string)
					}
					cleanup()
					emit(object{"type": "error", "text": reason})
					continue
				}
				if len(input) > 0 {
					// The initial foreground view is already in this turn. A
					// subsequent observe still revalidates the window and view ID.
					active.lastImage = done.result.imageKey
					active.frames++
					emit(object{"type": "frame", "count": active.frames})
				} else if active.pending == "" {
					input = []object{textInput("No fresh image for this correction. All prior views are stale. Ask the user to check the selected window if you need to see it.")}
				}
				if err := active.sendUser(l, thread, input); err != nil {
					return err
				}
				continue
			}
			if active == j.turn && !j.obsolete {
				active.compactObservation(&done.result)
			}
			if err := respond(j.id, done.result); err != nil {
				return err
			}
		case p, ok := <-l.in:
			if !ok {
				err := errors.New("Связь с Codex прервалась. Проверьте результат перед новой командой.")
				// Fail closed if there could still be input in flight. Otherwise
				// keep local controls and LIVE available until the next request.
				if reopen == nil || (active != nil && (active.runningSequence() || (active.job != nil && !active.job.local && !active.job.capture))) {
					return err
				}
				l.in, l.problem = nil, err
				history.stale = true
				resumableWindow = ""
				emit(object{"type": "offline", "text": err.Error()})
				if active != nil && (active.job == nil || !active.job.local) {
					cleanup()
					emit(object{"type": "unresponsive", "text": err.Error()})
				}
				continue
			}
			if usage.handle(p, emit) {
				continue
			}
			if p.Method == "" {
				if active == nil {
					continue
				}
				id := string(p.ID)
				if id == active.startID {
					var reply notice
					if p.Error != nil || json.Unmarshal(p.Result, &reply) != nil {
						reason := ""
						if p.Error != nil {
							reason = p.Error.Message
						}
						history.stale = true
						cleanup()
						emit(object{"type": "error", "text": responseError(reason)})
						continue
					}
					if err := active.accept(l, thread, reply.Turn.ID, emit); err != nil {
						return err
					}
				} else if active.steer[id] {
					delete(active.steer, id)
					if p.Error != nil {
						if err := stop(); err != nil {
							return err
						}
						emit(object{"type": "warning", "text": "Уточнение не принято. Запустите новую задачу."})
					}
				}
				continue
			}
			var n notice
			_ = json.Unmarshal(p.Params, &n)
			if len(p.ID) > 0 {
				if p.Method != "item/tool/call" {
					if err := l.decline(p.ID); err != nil {
						return err
					}
					continue
				}
				t := active
				if t == nil || t.holding || t.id == "" || n.Thread != thread || n.TurnID != t.id || n.CallID == "" || n.Namespace != "" || t.calls[n.CallID] || t.ctx.Err() != nil || t.job != nil || t.correctionsPending() || len(t.calls) >= 120 {
					if err := respond(p.ID, message(false, "Inactive, duplicate, busy or stale tool call. Do not replay.")); err != nil {
						return err
					}
					continue
				}
				t.reply.discard(emit)
				if t.firstTool.IsZero() {
					t.firstTool = time.Now()
				}
				t.calls[n.CallID] = true
				// Listing windows or reading the desktop inventory is not a
				// focus attempt. All other calls consume the first-read path.
				first := !t.foregroundAttempted
				if n.Tool != "window_list" && n.Tool != "desktop_overview" {
					t.foregroundAttempted = true
				}
				t.progressed(time.Now(), emit)
				if t.plan != nil && n.Tool != "vision_sequence" {
					if err := respond(p.ID, message(false, "Collect the pending edits first with vision_sequence after="+t.plan.token)); err != nil {
						return err
					}
					continue
				}
				if n.Tool == "vision_sequence" {
					plan, ahead, err := d.compileSequence(n.Arguments, t.plan)
					if !t.quick || err != nil {
						reason := "Local sequences disabled in the panel."
						if t.quick {
							reason = err.Error()
						}
						if err := respond(p.ID, message(false, reason)); err != nil {
							return err
						}
						continue
					}
					t.sequenceTotal = len(plan.batches)
					if t.plan != nil {
						t.sequenceTotal += t.plan.batches
					}
					plan.verified = func(checked int) {
						// Status is for the local panel only. A slow renderer must
						// never hold up input or trigger a new model request.
						select {
						case progress <- sequenceProgress{t, checked}:
						default:
						}
					}
					emit(object{"type": "tool", "name": "vision_sequence"})
					if ahead {
						planSequence++
						token := "plan-" + strconv.FormatUint(planSequence, 10)
						t.startSequence(d, plan, token)
						if err := respond(p.ID, message(true, "Queued, no outcome yet. Call vision_sequence with after="+token+" to collect before replying, or append independent batches with this token and plan_next=true.")); err != nil {
							return err
						}
					} else {
						prev := t.plan
						t.plan = nil
						run, cancel := context.WithTimeout(t.ctx, 60*time.Second)
						j := &job{turn: t, id: p.ID, sequence: true, cancel: func() {
							cancel()
							if prev != nil {
								prev.cancel()
							}
						}}
						t.job = j
						go func() {
							r := d.runSequence(run, plan, prev, t.scope, t.speed)
							select {
							case finished <- completion{j, r.result}:
							case <-ctx.Done():
							}
						}()
					}
					continue
				}
				if n.Tool == "vision_captions" {
					call, why := t.captionCall(n.Arguments)
					var event object
					if why == "" {
						event, why = d.captionEvent(t, call)
					}
					if why != "" {
						if err := respond(p.ID, message(false, why)); err != nil {
							return err
						}
						continue
					}
					// One native change per human message. Neither passive
					// frames nor transcribed audio can re-arm this grant.
					t.requestText = ""
					captionSequence++
					run, cancel := context.WithCancel(t.ctx)
					j := &job{turn: t, id: p.ID, cancel: cancel, captionID: strconv.FormatUint(captionSequence, 10), captionAck: make(chan string, 1)}
					t.job = j
					event["id"] = j.captionID
					emit(event)
					go func() {
						result := captionResponse(run, j.captionAck)
						select {
						case finished <- completion{j, result}:
						case <-ctx.Done():
						}
					}()
					continue
				}
				run, cancel := context.WithCancel(t.ctx)
				j := &job{turn: t, id: p.ID, cancel: cancel}
				t.job = j
				emit(object{"type": "tool", "name": n.Tool})
				frame := t.frameForResult()
				call := panelCall{speed: t.speed, scope: t.scope, shot: t.snapshot, stream: t.stream, quick: t.quick, first: first}
				prepareInput := t.prepareInput
				go func() {
					result := d.panelTool(run, n.Tool, n.Arguments, call)
					if prepareInput && (n.Tool == "window_focus" || n.Tool == "mouse_drag") {
						d.afterFocus(run, n.Arguments, call.speed, &result)
					}
					frame.attach(run, d, &result)
					select {
					case finished <- completion{j, result}:
					case <-ctx.Done():
					}
				}()
				continue
			}
			if active == nil || active.startID == "" || n.Thread != thread {
				continue
			}
			if p.Method == "turn/started" {
				if err := active.accept(l, thread, n.Turn.ID, emit); err != nil {
					return err
				}
				continue
			}
			if active.id == "" {
				continue
			}
			active.onNotification(p.Method, n, time.Now(), emit)
			if p.Method == "turn/completed" && n.Turn.ID == active.id {
				state := "done"
				reason := ""
				switch {
				case active.startTimedOut:
					state = "unresponsive"
					reason = startTimeoutMessage + " Задача остановлена без повтора. Проверьте результат перед новой командой."
				case !active.stopping.IsZero() || n.Turn.Status == "interrupted":
					state = "stopped"
				case n.Turn.Status != "completed":
					history.stale = true
					state = "error"
					reason = n.Turn.Error.description()
					if active.forbidden {
						reason = accessDenied
					}
				case active.runningSequence():
					state = "error"
					reason = "Серия остановлена без проверки результата. Проверьте окно перед продолжением."
				case active.correctionsPending():
					state = "error"
					reason = "Уточнение не успело примениться. Отправьте его ещё раз."
				}
				active.reply.discard(emit)
				if state == "done" {
					history.remember(active.question, active.answer)
					if active.answeredWindow != "" {
						recent = recentQuestion{window: active.answeredWindow, until: time.Now().Add(30 * time.Second)}
					}
				}
				d.svc.Log.Info("panel_turn", "outcome", state, "elapsed_ms", time.Since(active.started).Milliseconds(),
					"first_text_ms", elapsedMS(active.started, active.reply.first), "first_tool_ms", elapsedMS(active.started, active.firstTool),
					"longest_wait_s", active.longestWait, "cli_retries", active.retries,
					"context_tokens", history.tokens, "images", history.images, "image_bytes", history.bytes, "tools", len(active.calls))
				// Only an acknowledged model interruption has a previous turn
				// to reference. Local shortcuts and unstarted requests never do.
				resumableWindow = ""
				if active.takeover && (active.scope == "" || active.scope == "desktop") && state == "stopped" && n.Turn.Status == "interrupted" && !active.stopping.IsZero() {
					check, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
					resumableWindow = d.svc.LiveInputWindow(check)
					cancel()
				}
				cleanup()
				emit(object{"type": state, "text": reason, "can_resume": resumableWindow != ""})
			} else if n.TurnID == active.id && active.stopping.IsZero() && !active.runningSequence() && !active.holding && !active.correctionsPending() {
				active.handleReply(p.Method, n, emit)
			}
		}
	}
}
