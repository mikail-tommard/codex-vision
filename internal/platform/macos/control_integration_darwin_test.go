//go:build darwin && cgo

package macos

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"example.com/codex-vision/internal/config"
	"example.com/codex-vision/internal/mcpserver"
	"example.com/codex-vision/internal/platform"
	"example.com/codex-vision/internal/safety"
)

func nativeAppKitTest() bool {
	return os.Getenv("CODEX_VISION_NATIVE_INPUT_INTEGRATION") == "1" ||
		os.Getenv("CODEX_VISION_NATIVE_STREAM_INTEGRATION") == "1"
}

func init() {
	if nativeAppKitTest() {
		runtime.LockOSThread()
	}
}

func TestMain(m *testing.M) {
	if !nativeAppKitTest() {
		os.Exit(m.Run())
	}
	code := 1
	if err := RunBackgroundApp(func() error { code = m.Run(); return nil }); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(code)
}

const nativeControlFixture = `#import <AppKit/AppKit.h>
#include <stdio.h>
@interface TestPixels : NSView
@end
@implementation TestPixels
- (BOOL)isOpaque {return YES;}
- (void)drawRect:(NSRect)dirty {
 [[NSColor whiteColor] setFill]; NSRectFill(self.bounds);
 for (int y=0;y<540;y+=16) for(int x=0;x<960;x+=32) {
   [[NSColor colorWithSRGBRed:((x+3*y)%541)/540.0 green:((x*3+y)%257)/256.0 blue:((x+y*5)%769)/768.0 alpha:1] setFill];
   NSRectFill(NSMakeRect(x,y,30,13));
 }
 [[NSColor colorWithSRGBRed:1 green:0 blue:0 alpha:1] setFill]; NSRectFill(NSMakeRect(0,440,100,100));
 [[NSColor colorWithSRGBRed:0 green:0 blue:1 alpha:1] setFill]; NSRectFill(NSMakeRect(0,0,100,100));
 [[NSColor colorWithSRGBRed:0 green:1 blue:0 alpha:1] setFill]; NSRectFill(NSMakeRect(860,440,100,100));
}
@end
@interface Fixture : NSObject<NSApplicationDelegate>
@property(strong) NSWindow *window;
@property(strong) NSWindow *cover;
@property(strong) NSButton *button;
@property(strong) NSMutableArray *retired;
@end
@implementation Fixture
- (void)addButton {
 self.button=[[NSButton alloc] initWithFrame:NSMakeRect(40,100,130,32)];
 self.button.title=@"Execute";self.button.bezelStyle=NSBezelStyleRounded;
 self.button.target=self;self.button.action=@selector(clicked:);
 [self.window.contentView addSubview:self.button];
}
- (void)clicked:(id)sender {puts("CLICKED");fflush(stdout);}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
 self.window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,480,240) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
 self.window.title=@"Codex Vision controlled native fixture";
 self.retired=[NSMutableArray array];
 self.window.representedURL=[NSURL fileURLWithPath:[NSProcessInfo.processInfo.arguments[1] stringByAppendingPathComponent:@"document-a"]];
 [self addButton];[self.window center];
 if(getenv("CV_STREAM_FIXTURE")){
    self.window.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.window.ignoresMouseEvents=YES;
    [self.window orderFrontRegardless];
 }else{[self.window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];}
 puts("READY");fflush(stdout);
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
  char *line=NULL;size_t capacity=0;
  while(getline(&line,&capacity,stdin)>0){NSString *command=[@(line) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
   dispatch_sync(dispatch_get_main_queue(), ^{
    if([command isEqual:@"document"]){self.window.representedURL=[NSURL fileURLWithPath:[NSProcessInfo.processInfo.arguments[1] stringByAppendingPathComponent:@"document-b"]];self.window.title=@"Codex Vision controlled native fixture";puts("DOCUMENT");}
    else if([command isEqual:@"replace"]){[self.retired addObject:self.button];[self.button removeFromSuperview];self.button=nil;[self addButton];puts("REPLACED");}
    else if([command isEqual:@"playback"]){
     self.button.title=@"Play";
     [self.button setFrameOrigin:NSMakePoint(self.button.frame.origin.x<200?300:40,100)];
     [self.window displayIfNeeded];puts("MOVED");
    }
    else if([command isEqual:@"pixels"]){
     [self.window setContentSize:NSMakeSize(960,540)];
     self.window.contentView=[[TestPixels alloc] initWithFrame:NSMakeRect(0,0,960,540)];
     [self.window center];[self.window display];puts("PIXELS");
    }
    else if([command isEqual:@"cover"]){
     self.cover=[[NSWindow alloc] initWithContentRect:self.window.frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
     self.cover.collectionBehavior=self.window.collectionBehavior;
     self.cover.level=self.window.level+1;self.cover.backgroundColor=NSColor.grayColor;
     self.cover.ignoresMouseEvents=YES;[self.cover orderFrontRegardless];[self.cover display];puts("COVERED");
    }
    fflush(stdout);
   });
  }
  free(line);
 });
}
@end
int main(int argc,const char **argv){@autoreleasepool{
 if(argc!=2)return 2;NSApplication *app=NSApplication.sharedApplication;
 [app setActivationPolicy:getenv("CV_STREAM_FIXTURE")?NSApplicationActivationPolicyAccessory:NSApplicationActivationPolicyRegular];Fixture *fixture=[Fixture new];app.delegate=fixture;[app run];return 0;
}}`

func buildNativeControlFixture(t *testing.T) (string, string) {
	t.Helper()
	dir := t.TempDir()
	source, binary := filepath.Join(dir, "fixture.m"), filepath.Join(dir, "native-fixture")
	if err := os.WriteFile(source, []byte(nativeControlFixture), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if out, err := exec.CommandContext(ctx, "clang", "-fobjc-arc", "-framework", "AppKit", source, "-o", binary).CombinedOutput(); err != nil {
		t.Fatalf("compile native GUI fixture: %v: %s", err, out)
	}
	return binary, dir
}

func TestNativeControlledFixtureCompiles(t *testing.T) { buildNativeControlFixture(t) }

type countedNativeDesktop struct {
	*Desktop
	executions int
}

func (d *countedNativeDesktop) Execute(ctx context.Context, a platform.Action) error {
	d.executions++
	return d.Desktop.Execute(ctx, a)
}

func launchNativeFixture(t *testing.T, passive bool) (context.Context, string, string, io.WriteCloser, func(*testing.T, string)) {
	t.Helper()
	binary, dir := buildNativeControlFixture(t)
	realBinary, err := filepath.EvalSymlinks(binary)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	cmd := exec.CommandContext(ctx, binary, dir)
	if passive {
		cmd.Env = append(os.Environ(), "CV_STREAM_FIXTURE=1")
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		cancel()
		t.Fatal(err)
	}
	t.Cleanup(func() { cancel(); _ = cmd.Wait() })
	reader := bufio.NewReader(stdout)
	reply := func(t *testing.T, wanted string) {
		t.Helper()
		result := make(chan string, 1)
		go func() { line, _ := reader.ReadString('\n'); result <- strings.TrimSpace(line) }()
		select {
		case line := <-result:
			if line != wanted {
				t.Fatalf("fixture response: want %q, got %q", wanted, line)
			}
		case <-ctx.Done():
			t.Fatal("native fixture timed out", ctx.Err())
		}
	}
	reply(t, "READY")
	return ctx, dir, realBinary, stdin, reply
}

// Explicit input opt-in is distinct from the existing read-only integration
// flag. Only our freshly compiled fixture executable is locally allowlisted.
func TestNativeControlledUIIntegration(t *testing.T) {
	if os.Getenv("CODEX_VISION_NATIVE_INPUT_INTEGRATION") != "1" {
		t.Skip("requires explicit CODEX_VISION_NATIVE_INPUT_INTEGRATION=1 and unlocked macOS GUI")
	}
	p, err := Permissions(false)
	if err != nil {
		t.Fatal(err)
	}
	if !statusBool(p["unlocked_console"]) || !statusBool(p["accessibility_permission"]) || !statusBool(p["post_event_permission"]) {
		t.Skip("native input unavailable: console, Accessibility and post-event permissions are required; no input was attempted")
	}
	ctx, dir, realBinary, stdin, reply := launchNativeFixture(t, false)
	d, err := New()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Release() })
	var w platform.Window
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		w, err = d.Active(ctx)
		if err == nil && platform.ProcessEqual(w.Process, realBinary) {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-time.After(20 * time.Millisecond):
		}
	}
	if err != nil || !platform.ProcessEqual(w.Process, realBinary) {
		t.Fatal("fixture foreground not confirmed; no input attempted", err)
	}
	read := func() (platform.ControlSnapshot, platform.UIControl) {
		t.Helper()
		raw, err := d.ReadControls(ctx, w, 256)
		if err != nil || raw.Truncated || raw.Context == nil {
			t.Fatal("native control snapshot unavailable", err)
		}
		for _, c := range raw.Controls {
			if c.Label == "Execute" && c.Role == "AXButton" && c.Identity != "" {
				return raw, c
			}
		}
		t.Fatal("fixture button missing native identity")
		return raw, platform.UIControl{}
	}
	before, old := read()
	if _, err := fmt.Fprintln(stdin, "replace"); err != nil {
		t.Fatal(err)
	}
	reply(t, "REPLACED")
	_, fresh := read()
	if old.Identity == fresh.Identity || old.Label != fresh.Label || old.Bounds != fresh.Bounds {
		t.Fatal("fixture did not replace an otherwise identical native element")
	}
	cfg := config.Default()
	cfg.Mode, cfg.LocalApproval, cfg.ConfirmEachAction = "assist", true, false
	cfg.Allow, cfg.AllowedProcesses = []string{"mouse_click"}, []string{realBinary}
	cfg.StopFile = filepath.Join(dir, "stop")
	backend := &countedNativeDesktop{Desktop: d}
	session := safety.New(cfg, backend, slog.New(slog.NewJSONHandler(io.Discard, nil)))
	action := func(raw platform.ControlSnapshot, c platform.UIControl) platform.Action {
		return platform.Action{Tool: "mouse_click", WindowID: w.ID, X: c.Bounds.X + c.Bounds.Width/2, Y: c.Bounds.Y + c.Bounds.Height/2, Button: "left", Count: 1, ControlExpected: &c, ControlUniqueSelector: true, ControlMaxNodes: 256, ContextExpected: raw.Context}
	}
	if err := session.Execute(ctx, action(before, old)); err == nil || backend.executions != 0 {
		t.Fatal("same-looking replacement received native input", err)
	}
	t.Run("document_context", func(t *testing.T) {
		if before.Context.Kind != "native_window_document" {
			t.Skip("fixture/OS does not expose AXDocument; document-context behavior remains unverified")
		}
		if _, err := fmt.Fprintln(stdin, "document"); err != nil {
			t.Fatal(err)
		}
		reply(t, "DOCUMENT")
		after, _ := read()
		afterWindow, err := d.Active(ctx)
		if err != nil || afterWindow.ID != w.ID || afterWindow.Title != w.Title {
			t.Fatal("fixture did not preserve window ID/title across document switch", err)
		}
		if platform.MatchUIContext(before.Context, after.Context) {
			t.Fatal("document switch retained old context")
		}
	})
	current, target := read()
	if err := session.Execute(ctx, action(current, target)); err != nil {
		t.Fatal("verified native fixture click failed", err)
	}
	reply(t, "CLICKED") // Application callback, not just OS event acceptance.

	// Optional end-to-end timing in the same controlled app. Never benchmark
	// against the user's active documents or use real desktop contents.
	if os.Getenv("CODEX_VISION_LIVE_TIMINGS") == "1" {
		t.Run("panel", func(t *testing.T) {
			_, svc := mcpserver.New(cfg, backend, slog.New(slog.NewJSONHandler(io.Discard, nil)))
			defer svc.Close()
			svc.ForegroundCapture = true
			for _, kind := range []string{"center", "hint", "click"} {
				samples := make([]time.Duration, 0, 5)
				for range 5 {
					start := time.Now()
					rect, err := svc.LiveShortcut(ctx, kind, "Execute", "rapid")
					if err != nil {
						t.Fatal(kind, err)
					}
					if kind == "click" {
						reply(t, "CLICKED")
					}
					samples = append(samples, time.Since(start))
					if kind != "center" && rect != target.Bounds {
						t.Fatal("incorrect target")
					}
				}
				slices.Sort(samples)
				t.Logf("%s n=5 min=%s median=%s max=%s", kind, samples[0], samples[2], samples[4])
			}
		})
		if path := os.Getenv("CODEX_VISION_LIVE_HELPER"); path != "" {
			t.Run("packaged_helper", func(t *testing.T) {
				// No network, screenshots or user configuration. Input authorization
				// is restricted to this test's newly compiled fixture executable.
				cfg.Images = false
				cfg.AuditFile = filepath.Join(dir, "test.audit.jsonl")
				b, err := json.Marshal(cfg)
				if err != nil {
					t.Fatal(err)
				}
				p := filepath.Join(dir, "helper.json")
				if err = os.WriteFile(p, b, 0600); err != nil {
					t.Fatal(err)
				}
				helper := exec.CommandContext(ctx, path, "--codex", "", "--assist", "--config", p)
				writer, err := helper.StdinPipe()
				if err != nil {
					t.Fatal(err)
				}
				reader, err := helper.StdoutPipe()
				if err != nil {
					t.Fatal(err)
				}
				if err := helper.Start(); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { writer.Close(); _ = helper.Wait() })
				events := json.NewDecoder(reader)
				await := func(want string) {
					t.Helper()
					for {
						var e struct{ Type, Name, Text string }
						if err := events.Decode(&e); err != nil {
							t.Fatal(err)
						}
						switch e.Type {
						case "ready", "frame", "error", "fatal", "stopped":
							t.Fatalf("unexpected helper event: %+v", e)
						case "tool":
							if e.Name != "local_click" {
								t.Fatal("expected a local click", e.Name)
							}
						}
						if e.Type == want {
							return
						}
					}
				}
				await("local_ready")
				samples := make([]time.Duration, 0, 5)
				for range 5 {
					if _, err := fmt.Fprintln(stdin, "playback"); err != nil {
						t.Fatal(err)
					}
					reply(t, "MOVED")
					start := time.Now()
					if _, err := fmt.Fprintln(writer, `{"type":"submit","quick":true,"speed":"rapid","text":"нажми кнопку Play"}`); err != nil {
						t.Fatal(err)
					}
					await("done")
					reply(t, "CLICKED")
					samples = append(samples, time.Since(start))
				}
				slices.Sort(samples)
				t.Logf("moving button, text to confirmed click n=5 min=%s median=%s max=%s", samples[0], samples[2], samples[4])
			})
		}
	}
	if os.Getenv("CODEX_VISION_LIVE_CAPTURE_TIMINGS") == "1" {
		t.Run("capture", func(t *testing.T) {
			if !statusBool(p["screen_capture_permission"]) {
				t.Skip("requires existing Screen Recording permission")
			}
			if _, err := fmt.Fprintln(stdin, "pixels"); err != nil {
				t.Fatal(err)
			}
			reply(t, "PIXELS")
			// Allow the compositor to present an opaque test pattern.
			time.Sleep(180 * time.Millisecond)
			samples := make([]time.Duration, 0, 7)
			for range 7 {
				view, err := d.Active(ctx)
				if err != nil || view.ID != w.ID || view.Process != w.Process || view.Bounds.Width != 960 || view.Bounds.Height < 540 {
					t.Fatal("test window is not foreground or has unexpected size", err)
				}
				r := platform.Rect{X: view.Bounds.X + 16, Y: view.Bounds.Y + view.Bounds.Height - 524, Width: 928, Height: 508}
				start := time.Now()
				im, err := d.Capture(ctx, r)
				samples = append(samples, time.Since(start))
				if err != nil {
					t.Fatal(err)
				}
				if im.Bounds().Dx() != r.Width || im.Bounds().Dy() != r.Height {
					t.Fatal("incorrect capture dimensions")
				}
				for i, point := range [][2]int{{32, 32}, {r.Width - 32, 32}, {32, r.Height - 32}} {
					red, green, blue, alpha := im.At(point[0], point[1]).RGBA()
					rgb := [3]uint32{red, green, blue}
					// Hardware profiles (notably Display P3) change raw values.
					// Check channel dominance and orientation across profiles.
					if alpha != 65535 || rgb[i] < 45000 || rgb[i] < 23000+max(rgb[(i+1)%3], rgb[(i+2)%3]) {
						t.Fatalf("unexpected color, alpha or orientation in test swatch %d, RGB=%v alpha=%d", i, rgb, alpha)
					}
				}
			}
			slices.Sort(samples)
			t.Logf("928 x 508 native capture n=7 min=%s median=%s max=%s", samples[0], samples[3], samples[6])
			if _, err := fmt.Fprintln(stdin, "cover"); err != nil {
				t.Fatal(err)
			}
			reply(t, "COVERED")
			time.Sleep(180 * time.Millisecond)
			view, err := d.Active(ctx)
			if err != nil || view.ID != w.ID || view.Process != w.Process {
				t.Fatal("covered fixture lost focus", err)
			}
			at := view.Bounds.Height - 540 + 48
			cover, err := d.Capture(ctx, platform.Rect{X: view.Bounds.X + 40, Y: view.Bounds.Y + at - 8, Width: 16, Height: 16})
			if err != nil {
				t.Fatal(err)
			}
			red, green, blue, _ := cover.At(8, 8).RGBA()
			if max(red, green, blue)-min(red, green, blue) > 7000 {
				t.Fatal("opaque gray cover missing")
			}
			behind, err := d.CaptureWindow(ctx, view)
			if err != nil {
				t.Fatal(err)
			}
			red, green, blue, _ = behind.At(48, at).RGBA()
			if red < 45000 || red < max(green, blue)+23000 {
				t.Fatal("isolated capture did not see red under cover")
			}
			t.Log("isolated window capture verified below a fully opaque cover")
		})
	}
}
