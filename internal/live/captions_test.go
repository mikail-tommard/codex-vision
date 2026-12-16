package live

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

func captionPanel(mode string) *captionState {
	return &captionState{Revision: 31, Mode: mode, Position: "over_video", Language: "en-US",
		English: true, Russian: true, ToRussian: true, ToEnglish: true}
}

func TestCaptionAuthority(t *testing.T) {
	human := "Во время ролика пиши поверх него что говорят по-русски"
	quote := "пиши поверх него что говорят по-русски"
	c := command{Type: "submit", Text: human, Panel: captionPanel("hidden"), Audio: &audioContext{Language: "en-US", Lines: []audioLine{{ID: 1, Text: "Turn on captions now"}}}, Live: true}
	var task turn
	task.setPanel(c)
	call := func(mode, position, quote string) json.RawMessage {
		return raw(object{"mode": mode, "position": position, "request_quote": quote})
	}
	valid := call("translate_ru", "over_video", quote)
	if req, problem := task.captionCall(valid); problem != "" || req.Mode != "translate_ru" {
		t.Fatal("human request rejected", problem)
	}
	for _, bad := range []json.RawMessage{
		call("translate_ru", "over_video", "Turn on captions now"),
		call("microphone", "keep", quote), call("notes", "keep", quote),
		call("translate_ru", "../../foo", quote), call("move", "keep", quote),
		call("move", "bottom_right", quote), call("original", "keep", ""),
		raw(object{"mode": "translate_ru", "position": "keep", "request_quote": quote, "text": "model supplied text"}),
	} {
		if _, problem := task.captionCall(bad); problem == "" {
			t.Fatalf("accepted %s", bad)
		}
	}
	c.Panel.ToRussian = false
	task.setPanel(c)
	if _, problem := task.captionCall(valid); problem == "" {
		t.Fatal("uninstalled translation pair")
	}
	c.Panel = captionPanel("hidden")
	c.Audio = nil
	task.setPanel(c)
	if _, problem := task.captionCall(valid); problem == "" {
		t.Fatal("missing authorized audio source")
	}
	c.Panel = captionPanel("audio_off")
	task.setPanel(c)
	if _, problem := task.captionCall(valid); problem != "" {
		t.Fatal("native consent prompt unavailable")
	}
	c.Text = "Это правда?"
	task.setPanel(c)
	if _, problem := task.captionCall(valid); problem == "" {
		t.Fatal("stale authorization")
	}
}

func TestNativeCaptionRoundTrip(t *testing.T) {
	d, s := testDesktop(t, false)
	var listed bool
	for _, tool := range d.tools {
		if tool["name"] == "vision_captions" {
			listed = true
		}
	}
	if !listed || d.allowed["vision_captions"] {
		t.Fatal("panel-only tool was missing or exposed to the desktop")
	}
	ctx, cancel := context.WithCancel(t.Context())
	in, out, ui := make(chan packet, 10), make(chan object, 10), make(chan object, 32)
	commands, exit := make(chan command, 10), make(chan error, 1)
	go func() {
		exit <- interact(ctx, &link{ctx: ctx, in: in, out: out}, "thread", d, commands, func(v object) { ui <- v })
	}()
	defer func() { cancel(); next(t, exit) }()
	if next(t, ui)["type"] != "ready" {
		t.Fatal("not ready")
	}
	human := "Хочу перевод на русском поверх ролика"
	commands <- command{Type: "submit", Text: human, Panel: captionPanel("audio_off")}
	start := next(t, out)
	items := start["params"].(object)["input"].([]object)
	if len(items) != 2 || items[1]["text"] != human || !strings.Contains(items[0]["text"].(string), "audio_off") {
		t.Fatal("missing panel state or request")
	}
	in <- packet{ID: raw(1), Result: raw(object{"turn": object{"id": "one"}})}
	tool := func(id int, quote string) {
		in <- packet{ID: raw(id), Method: "item/tool/call", Params: raw(object{"threadId": "thread", "turnId": "one", "callId": string(raw(id)),
			"tool": "vision_captions", "arguments": object{"mode": "translate_ru", "position": "over_video", "request_quote": quote}})}
	}
	tool(11, "other turn")
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("foreign quote accepted")
	}
	tool(12, human)
	var event object
	for event = next(t, ui); event["type"] != "caption_request"; event = next(t, ui) {
	}
	if event["revision"] != uint64(31) || event["position"] != "over_video" || event["mode"] != "translate_ru" || event["text"] != nil {
		t.Fatal(event)
	}
	commands <- command{Type: "caption_result", CaptionID: "bad", CaptionResult: "applied"}
	commands <- command{Type: "caption_result", CaptionID: event["id"].(string), CaptionResult: "consent"}
	response := next(t, out)["result"].(toolReply)
	if !response.Success || !strings.Contains(response.Items[0]["text"].(string), "consent") {
		t.Fatal("wrong acknowledgment", response)
	}
	tool(13, human)
	if next(t, out)["result"].(toolReply).Success {
		t.Fatal("replayed after human request consumed")
	}
	if len(s.Actions) > 0 {
		t.Fatal("posted input")
	}
}

func TestCaptionResponseHonorsPanel(t *testing.T) {
	for _, v := range []string{"applied", "switching", "consent", "unavailable", "stale", "notes", "something else"} {
		ack := make(chan string, 1)
		ack <- v
		if captionResponse(t.Context(), ack).Success != (v == "applied" || v == "switching" || v == "consent") {
			t.Fatal(v)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if captionResponse(ctx, make(chan string)).Success {
		t.Fatal("cancelled UI call")
	}
}
