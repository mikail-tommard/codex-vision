package live

import (
	"context"
	"time"

	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/platform"
)

// Only the native panel can request this local OCR pass. Keep one worker
// even across rapid stop/start cycles. Never enqueue frames behind a scan.
type videoReader struct {
	done chan videoResult
	busy bool
	stop context.CancelFunc
}

type videoResult struct {
	stream       *mcpserver.LiveStream
	id, revision uint64
	lines        []platform.VideoTextLine
}

func newVideoReader() *videoReader { return &videoReader{done: make(chan videoResult, 1)} }

func (v *videoReader) cancel() {
	if v.stop != nil {
		v.stop()
		v.stop = nil
	}
}

func (v *videoReader) handle(ctx context.Context, stream *mcpserver.LiveStream, c command, emit func(object)) {
	if c.Type == "video_text_off" {
		v.cancel()
		return
	}
	if stream == nil || !c.Live || c.Scope != "desktop" || c.ScanID == 0 || !c.Region.Valid() || v.busy {
		emit(object{"type": "video_text", "scan_id": c.ScanID, "revision": uint64(0)})
		return
	}
	run, cancel := context.WithTimeout(ctx, 3*time.Second)
	v.stop, v.busy = cancel, true
	go func() {
		lines, revision, err := stream.VideoText(run, c.Region, c.After)
		if err != nil || run.Err() != nil {
			lines, revision = nil, 0
		}
		v.done <- videoResult{stream, c.ScanID, revision, lines}
	}()
}

func (v *videoReader) complete(ctx context.Context, stream *mcpserver.LiveStream, result videoResult, emit func(object)) {
	v.busy = false
	if v.stop == nil || stream != result.stream || ctx.Err() != nil {
		return
	}
	v.cancel()
	emit(object{"type": "video_text", "scan_id": result.id, "revision": result.revision, "labels": result.lines})
}
