package live

import (
	"context"
	"strings"
	"unicode"

	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/platform"
)

type shortcut struct {
	kind, label string
	repeat      int
}

// Only exact navigation phrases can repeat locally. Never strip a quantity
// from a button label, quoted text, or a request with another clause.
func navigation(words string) shortcut {
	var repetitions int
	for _, quantity := range []struct {
		name string
		n    int
	}{
		{"два раза", 2}, {"дважды", 2}, {"2 раза", 2}, {"три раза", 3}, {"трижды", 3}, {"3 раза", 3},
		{"четыре раза", 4}, {"4 раза", 4}, {"пять раз", 5}, {"5 раз", 5},
		{"twice", 2}, {"two times", 2}, {"three times", 3}, {"four times", 4}, {"five times", 5},
	} {
		if base, ok := strings.CutSuffix(words, " "+quantity.name); ok {
			words, repetitions = base, quantity.n
			break
		}
		if before, after, ok := strings.Cut(words, " "+quantity.name+" "); ok &&
			(before == "прокрути" || before == "пролистай") && (after == "вверх" || after == "вниз") {
			words, repetitions = before+" "+after, quantity.n
			break
		}
	}
	switch words {
	case "прокрути вверх", "пролистай вверх", "листай вверх", "прокрути страницу вверх",
		"прокрутить вверх", "пролистать вверх", "листать вверх", "scroll up":
		return shortcut{kind: "up", repeat: repetitions}
	case "прокрути вниз", "пролистай вниз", "листай вниз", "прокрути страницу вниз",
		"прокрутить вниз", "пролистать вниз", "листать вниз", "scroll down":
		return shortcut{kind: "down", repeat: repetitions}
	case "на страницу вниз", "страницу вниз", "page down":
		return shortcut{kind: "PAGEDOWN", repeat: repetitions}
	case "на страницу вверх", "страницу вверх", "page up":
		return shortcut{kind: "PAGEUP", repeat: repetitions}
	case "нажми таб", "нажми tab", "нажми табуляцию", "нажми клавишу табуляции", "press tab":
		return shortcut{kind: "TAB", repeat: repetitions}
	}
	return shortcut{}
}

func buttonHint(kind string) bool {
	switch kind {
	case "hint", "ring", "arrow", "underline":
		return true
	}
	return false
}

// Keep the grammar deliberately small. A question, negation, compound request
// or free-form text is never interpreted as an instant pointer/key command.
func parseShortcut(text string, assist, review bool) shortcut {
	if strings.ContainsAny(text, "\r\n\t") || len(text) > 400 {
		return shortcut{}
	}
	words := strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(text), "."))
	lower := strings.ToLower(words)
	switch lower {
	case "покажи центр окна", "покажи центра окна", "покажи центр этого окна", "покажи середину окна", "show window center", "show the center of the window":
		return shortcut{kind: "center"}
	}
	if assist {
		if q := navigation(lower); q.kind != "" {
			return q
		}
	}
	for _, p := range []struct{ prefix, kind string }{
		{"покажи надпись ", "text"}, {"найди надпись ", "text"}, {"find text ", "text"}, {"show text ", "text"},
		{"покажи папку ", "folder"}, {"где папка ", "folder"},
		{"покажи стрелкой на кнопку ", "arrow"}, {"укажи стрелкой на кнопку ", "arrow"}, {"draw an arrow to button ", "arrow"},
		{"подчеркни кнопку ", "underline"}, {"underline button ", "underline"}, {"underline the button ", "underline"},
		{"обведи кнопку ", "ring"}, {"circle button ", "ring"}, {"circle the button ", "ring"},
		{"покажи кнопку ", "hint"}, {"где кнопка ", "hint"}, {"show button ", "hint"}, {"show the button ", "hint"},
		{"наведи курсор на кнопку ", "point"}, {"наведи на кнопку ", "point"}, {"point to button ", "point"},
		{"нажми кнопку ", "click"}, {"click button ", "click"},
	} {
		if !strings.HasPrefix(lower, p.prefix) || (!buttonHint(p.kind) && p.kind != "text" && p.kind != "folder" && !assist) {
			continue
		}
		// Normalized label for lookup only. The actual native label, identity and
		// document context from the provider are retained for input authorization.
		label := strings.TrimSpace(strings.TrimPrefix(lower, p.prefix))
		if buttonHint(p.kind) || p.kind == "folder" {
			label = strings.TrimSuffix(label, "?")
		}
		if len(label) > 1 && strings.HasPrefix(label, "\"") && strings.HasSuffix(label, "\"") {
			label = label[1 : len(label)-1]
		}
		if strings.HasPrefix(label, "«") && strings.HasSuffix(label, "»") {
			label = strings.TrimSuffix(strings.TrimPrefix(label, "«"), "»")
		}
		if label == "" || len([]rune(label)) > 64 || strings.ContainsAny(label, "?!.:;,&\"«»") || strings.Contains(label, " и ") || strings.Contains(label, " and ") ||
			strings.IndexFunc(label, unicode.IsControl) >= 0 {
			return shortcut{}
		}
		// The offline Russian model splits the spoken English name "docs".
		// Restrict this correction to a complete, read-only search phrase.
		if p.kind == "folder" || p.kind == "text" {
			switch label {
			case "докс", "док с", "дог с":
				return shortcut{kind: "text", label: "docs"}
			}
		}
		if p.kind == "folder" {
			if strings.ContainsAny(label, "/\\") || len(strings.Fields(label)) != 1 {
				return shortcut{}
			}
			return shortcut{kind: "text", label: label}
		}
		// General button clicks require local review. With per-action prompts
		// disabled, accelerate only explicit playback/zoom controls. Let the model
		// reason about contextual or consequential commands instead.
		if p.kind == "click" && !review {
			switch label {
			case "пауза", "воспроизвести", "приблизить", "отдалить", "pause", "play", "zoom in", "zoom out":
			default:
				return shortcut{}
			}
		}
		return shortcut{kind: p.kind, label: label}
	}
	return shortcut{}
}

// Only resolve a button or window locally while the user is still talking.
// No OCR, screenshots, clicks or pointer movement can originate here.
func speechHint(text string) shortcut {
	q := parseShortcut(text, true, true)
	switch q.kind {
	case "point", "click":
		return shortcut{kind: "hint", label: q.label}
	}
	if buttonHint(q.kind) || q.kind == "center" {
		return q
	}
	return shortcut{}
}

func (d *Desktop) quick(ctx context.Context, q shortcut, speed string) toolReply {
	return d.quickOn(ctx, q, speed, nil)
}

func (d *Desktop) quickOn(ctx context.Context, q shortcut, speed string, stream *mcpserver.LiveStream) toolReply {
	return d.quickPrepared(ctx, q, speed, stream, nil)
}

func (d *Desktop) quickPrepared(ctx context.Context, q shortcut, speed string, stream *mcpserver.LiveStream, candidate *mcpserver.LiveButton) toolReply {
	var r platform.Rect
	var err error
	if candidate != nil && (q.kind == "click" || q.kind == "point") {
		r, err = d.svc.UseLiveButton(ctx, q.kind, q.label, speed, candidate)
	} else if q.repeat != 0 {
		err = d.svc.LiveNavigation(ctx, q.kind, speed, q.repeat)
	} else if q.kind == "text" && stream != nil {
		r, err = stream.LocateText(ctx, q.label)
	} else {
		kind := q.kind
		if buttonHint(kind) {
			kind = "hint"
		}
		r, err = d.svc.LiveShortcut(ctx, kind, q.label, speed)
	}
	return shortcutResult(q, r, err)
}

func shortcutResult(q shortcut, r platform.Rect, err error) toolReply {
	if err != nil {
		if q.repeat != 0 {
			return message(false, "Серия остановлена. Часть действий могла выполниться. Проверьте окно перед продолжением.")
		}
		if q.kind == "text" {
			return message(false, "Не нашёл единственное совпадение. Проверьте надпись, доступ к экрану и настройку images.")
		}
		if buttonHint(q.kind) || q.kind == "center" {
			return message(false, "Не удалось подтвердить окно или однозначно определить кнопку.")
		}
		return message(false, "Действие не подтверждено. Проверьте активное окно и разрешения. Повтора не будет.")
	}
	out := message(true, "")
	switch q.kind {
	case "center":
		out.Marks = []mark{{Kind: "pointer", X: r.X + r.Width/2, Y: r.Y + r.Height/2}}
	case "underline":
		y := r.Y + r.Height - 1
		out.Marks = []mark{{Kind: "stroke", X: r.X, Y: y, Points: [][]int{{r.X + r.Width - 1, y}}}}
	case "arrow":
		// Approach from the right so that even a button on the left edge
		// can be pointed at. Coordinates here are already desktop points.
		x, y := r.X+r.Width/2, r.Y+r.Height/2
		out.Marks = []mark{{Kind: "arrow", X: x + min(100, r.Width/2+44), Y: y + 36, Points: [][]int{{x, y}}}}
	case "ring":
		out.Marks = []mark{{Kind: "ring", X: r.X, Y: r.Y, Width: r.Width, Height: r.Height}}
	case "hint", "text":
		out.Marks = []mark{{Kind: "box", X: r.X, Y: r.Y, Width: r.Width, Height: r.Height}}
	}
	return out
}
