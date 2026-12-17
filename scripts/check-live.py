#!/usr/bin/env python3
"""Exercise the local Live helper without observing or controlling the host."""
import argparse
import json
from pathlib import Path
import queue
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "bin/Codex Vision.app/Contents/Helpers/vision-session"


def check(model=False, model_id="", desktop=False, staged=False, live=False):
    desktop = desktop or live
    started = time.monotonic()
    helper = ROOT / "bin/live-build" / HELPER.relative_to(ROOT / "bin") if staged else HELPER
    process = subprocess.Popen(
        [str(helper), "--mock"], cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        text=True, encoding="utf-8",
    )
    lines = queue.Queue()

    def read():
        for line in process.stdout:
            lines.put(json.loads(line))
        lines.put({"type": "closed"})

    threading.Thread(target=read, daemon=True).start()
    submitted = None
    center = False
    observed = False
    try:
        while True:
            event = lines.get(timeout=max(0.1, 100 - (time.monotonic() - started)))
            kind = event["type"]
            if kind != "delta":
                print(f"{time.monotonic()-started:6.2f}s {kind} {event.get('name', '')}", flush=True)
            if kind == "ready":
                if event.get("mode") != "observe":
                    raise RuntimeError("expected guide mode")
                if live:
                    process.stdin.write(json.dumps({"type": "live_start", "scope": "desktop"}) + "\n")
                    process.stdin.flush()
                    continue
            if kind in {"ready", "live_ready"}:
                if not model:
                    if live:
                        process.stdin.write(json.dumps({"type": "live_stop"}) + "\n")
                        process.stdin.flush()
                        continue
                    return
                tool = "desktop_overview" if desktop else "desktop_observe"
                command = {
                    "type": "submit", "speed": "fast", "feed": True,
                    "scope": "desktop" if desktop else "",
                    "model": model_id, "live": live,
                    "text": f"Test of a synthetic screen. Using the attached {tool} image, "
                            "call vision_mark to put one pointer at the exact center of that image. "
                            "Do not do anything else. Answer only OK after the pointer is shown.",
                }
                submitted = time.monotonic()
                process.stdin.write(json.dumps(command) + "\n")
                process.stdin.flush()
            if kind == "tool" and event.get("name") == ("desktop_overview" if desktop else "desktop_observe"):
                observed = True
            if kind == "marks":
                if submitted is None:
                    raise RuntimeError("unexpected annotation before submission")
                elapsed = time.monotonic() - submitted
                print(f"{elapsed:.3f}s from submit to annotation",
                      [(m["kind"], m["x"], m["y"]) for m in event["marks"]], flush=True)
                center = any(m["kind"] == "pointer" and abs(m["x"] - (160 if desktop else 320)) <= 8
                             and abs(m["y"] - 240) <= 8 for m in event["marks"])
            if kind == "done":
                if not (center and observed):
                    raise RuntimeError("no verified annotation on the synthetic window")
                if live:
                    process.stdin.write(json.dumps({"type": "live_stop"}) + "\n")
                    process.stdin.flush()
                    continue
                return
            if live and kind == "live_stopped":
                return
            if kind in {"fatal", "error", "closed", "stopped", "offline", "unresponsive"}:
                raise RuntimeError(event.get("text", kind))
    finally:
        process.stdin.close()
        try:
            process.wait(8)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", action="store_true", help="send a synthetic test to Codex (uses the signed-in plan)")
    parser.add_argument("--model-id", default="", help="optional image-capable Codex model, standard speed")
    parser.add_argument("--desktop", action="store_true", help="use two synthetic displays, including one at negative X")
    parser.add_argument("--stage", action="store_true", help="check the staged app")
    parser.add_argument("--live", action="store_true", help="use a continuous synthetic source across both displays")
    args = parser.parse_args()
    check(args.model, args.model_id, args.desktop, args.stage, args.live)
