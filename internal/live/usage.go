package live

import (
	"encoding/json"
	"time"
)

// Keep account data out of model input, logs and panel replies. Only report
// the two Codex usage windows. Older CLIs may not expose either one.
type usageWindow struct {
	Percent *int  `json:"usedPercent"`
	Minutes int   `json:"windowDurationMins"`
	Reset   int64 `json:"resetsAt"`
}

type usageSnapshot struct {
	ID                 string `json:"limitId"`
	Primary, Secondary *usageWindow
}

func usageEvent(raw json.RawMessage) object {
	var response struct {
		Limits usageSnapshot            `json:"rateLimits"`
		ByID   map[string]usageSnapshot `json:"rateLimitsByLimitId"`
	}
	if json.Unmarshal(raw, &response) != nil {
		return nil
	}
	limits := response.Limits
	if codex, ok := response.ByID["codex"]; ok {
		limits = codex
	}
	if limits.ID != "" && limits.ID != "codex" {
		return nil
	}
	windows := make([]usageWindow, 0, 2)
	for _, w := range []*usageWindow{limits.Primary, limits.Secondary} {
		if w != nil && w.Percent != nil && *w.Percent >= 0 && *w.Percent <= 100 && w.Minutes > 0 && w.Minutes <= 525600 && w.Reset >= 0 && w.Reset < 253402300800 {
			windows = append(windows, *w)
		}
	}
	if len(windows) == 0 {
		return nil
	}
	return object{"type": "usage", "windows_usage": windows}
}

// Start only when the panel asks. Never hold up a turn or reuse a turn ID.
type usageMonitor struct {
	request        string
	next, deadline time.Time
}

func (u *usageMonitor) poll(l *link, now time.Time, manual bool, emit func(object)) {
	if u.request != "" && !now.Before(u.deadline) {
		u.request = ""
		emit(object{"type": "usage"})
	}
	if l.opening != nil || l.problem != nil || u.request != "" || (!manual && (u.next.IsZero() || now.Before(u.next))) {
		return
	}
	if manual && !u.next.IsZero() && now.Before(u.next.Add(-55*time.Second)) {
		return
	}
	u.next = now.Add(time.Minute)
	id, err := l.request("account/rateLimits/read", object{})
	if err != nil {
		return
	}
	u.request = id
	u.deadline = now.Add(12 * time.Second)
}

func (u *usageMonitor) handle(p packet, emit func(object)) bool {
	if p.Method == "account/rateLimits/updated" && len(p.ID) == 0 {
		if event := usageEvent(p.Params); event != nil {
			emit(event)
		}
		return true
	}
	if u.request == "" || p.Method != "" || string(p.ID) != u.request {
		return false
	}
	u.request = ""
	if event := usageEvent(p.Result); event != nil && p.Error == nil {
		emit(event)
	} else {
		emit(object{"type": "usage"})
	}
	return true
}
