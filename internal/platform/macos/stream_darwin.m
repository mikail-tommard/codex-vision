//go:build darwin && cgo

#import <AppKit/AppKit.h>
#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <unistd.h>
#include "bridge.h"

// One ScreenCaptureKit producer per display. Do not retain CMSampleBuffer
// history or encode frames on the video callback queue. The newest surface
// replaces the previous one even when the model is busy or idle.
API_AVAILABLE(macos(12.3))
@interface CVPanelDisplay : NSObject <SCStreamOutput, SCStreamDelegate> {
    SCStream *_stream;
    CVPixelBufferRef _latest;
    int64_t _revision;
    BOOL _closed;
    NSInteger _failure;
    CGDirectDisplayID _display;
    CGRect _bounds;
}
- (instancetype)initWithDisplay:(CGDirectDisplayID)display bounds:(CGRect)bounds;
- (void)start;
- (void)close;
- (int64_t)revision;
- (int64_t)copyPixels:(uint8_t *)rgba length:(size_t)length stride:(int)stride region:(const cv_capture_rect *)crop;
@end

@implementation CVPanelDisplay
- (instancetype)initWithDisplay:(CGDirectDisplayID)display bounds:(CGRect)bounds {
    if ((self = [super init])) {
        _display = display;
        _bounds = bounds;
    }
    return self;
}

- (void)finishWithError:(NSInteger)code {
    SCStream *old = nil;
    @synchronized (self) {
        if (_closed) return;
        _closed = YES;
        _failure = code ? code : -1;
        old = _stream;
        _stream = nil;
        if (_latest) CVPixelBufferRelease(_latest);
        _latest = NULL;
    }
    // Never block the frame callback or the caller stopping the panel.
    if (old) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            // Ventura may dereference the error out-parameter even when
            // detaching an otherwise valid output. Retain the output until
            // capture has stopped and always supply writable error storage.
            [old stopCaptureWithCompletionHandler:^(NSError *problem) {
                NSError *ignored = nil;
                [old removeStreamOutput:self type:SCStreamOutputTypeScreen error:&ignored];
            }];
        });
    }
}
- (void)close { [self finishWithError:-1]; }

- (void)start {
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error || !content) { [self finishWithError:error.code]; return; }
        SCDisplay *display = nil;
        for (SCDisplay *d in content.displays) {
            if (d.displayID == self->_display) { display = d; break; }
        }
        if (!display || !CGRectEqualToRect(CGDisplayBounds(self->_display), self->_bounds)) {
            [self finishWithError:-2]; return;
        }
        NSMutableArray<SCRunningApplication *> *exclude = [NSMutableArray array];
        for (SCRunningApplication *app in content.applications) {
            if (app.processID == getpid() ||
                (app.processID == getppid() && [app.bundleIdentifier isEqualToString:@"local.codexvision.panel"])) {
                [exclude addObject:app];
            }
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display
            excludingApplications:exclude exceptingWindows:@[]];
        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.width = (size_t)self->_bounds.size.width;
        config.height = (size_t)self->_bounds.size.height;
        config.queueDepth = 3;
        config.minimumFrameInterval = CMTimeMake(1, 8);
        config.pixelFormat = kCVPixelFormatType_32BGRA;
        config.colorSpaceName = kCGColorSpaceSRGB;
        config.showsCursor = NO;
        if (@available(macOS 13.0, *)) config.capturesAudio = NO;
        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
        dispatch_queue_t queue = dispatch_queue_create("local.codexvision.frames", DISPATCH_QUEUE_SERIAL);
        NSError *setup = nil;
        @synchronized (self) {
            if (self->_closed) return;
            if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:&setup]) {
                [self finishWithError:setup.code]; return;
            }
            self->_stream = stream;
            [stream startCaptureWithCompletionHandler:^(NSError *problem) {
                if (problem) [self finishWithError:problem.code];
            }];
        }
    }];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    [self finishWithError:error.code];
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample
        ofType:(SCStreamOutputType)type {
    @autoreleasepool {
        if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
        if (!attachments || !CFArrayGetCount(attachments)) return;
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
        NSNumber *status = info[SCStreamFrameInfoStatus];
        if (!status || status.integerValue == SCFrameStatusIdle) return;
        if (status.integerValue == SCFrameStatusStopped || status.integerValue == SCFrameStatusBlank ||
            status.integerValue == SCFrameStatusSuspended) {
            [self finishWithError:-3]; return;
        }
        if (status.integerValue != SCFrameStatusComplete) return;
        CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sample);
        if (!frame || CVPixelBufferGetWidth(frame) != (size_t)_bounds.size.width ||
            CVPixelBufferGetHeight(frame) != (size_t)_bounds.size.height ||
            CVPixelBufferGetPixelFormatType(frame) != kCVPixelFormatType_32BGRA) {
            [self finishWithError:-4]; return;
        }
        @synchronized (self) {
            if (_closed || _stream != stream) return;
            CVPixelBufferRetain(frame);
            if (_latest) CVPixelBufferRelease(_latest);
            _latest = frame;
            _revision++;
        }
    }
}

- (int64_t)revision {
    if (!CGRectEqualToRect(CGDisplayBounds(_display), _bounds)) return -2;
    @synchronized (self) { return _closed ? -labs(_failure) : _revision; }
}
- (int64_t)copyPixels:(uint8_t *)rgba length:(size_t)length stride:(int)stride region:(const cv_capture_rect *)crop {
    size_t width = (size_t)_bounds.size.width, height = (size_t)_bounds.size.height;
    if (crop) {
        if (crop->x < 0 || crop->y < 0 || crop->width < 1 || crop->height < 1 ||
            (size_t)crop->x + crop->width > width || (size_t)crop->y + crop->height > height) return -5;
        width = crop->width;
        height = crop->height;
    }
    if (!rgba || !height || stride < 1 || (size_t)stride < width * 4 ||
        length < (height - 1) * (size_t)stride + width * 4) return -5;
    CVPixelBufferRef src;
    int64_t revision;
    @synchronized (self) {
        if (_closed || !_latest) return -1;
        src = CVPixelBufferRetain(_latest);
        revision = _revision;
    }
    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        CVPixelBufferRelease(src);
        return -6;
    }
    vImage_Buffer from = {CVPixelBufferGetBaseAddress(src), height, width, CVPixelBufferGetBytesPerRow(src)};
    if (crop && from.data) from.data = (uint8_t *)from.data + crop->y * from.rowBytes + (size_t)crop->x * 4;
    vImage_Buffer to = {rgba, height, width, (size_t)stride};
    const uint8_t channels[4] = {2, 1, 0, 3};
    vImage_Error error = from.data ? vImagePermuteChannels_ARGB8888(&from, &to, channels, kvImageNoFlags) : -1;
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(src);
    return error == kvImageNoError ? revision : -7;
}
@end

void *cv_stream_start(uint32_t display, cv_capture_rect expected) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            CGRect r = CGRectMake(expected.x, expected.y, expected.width, expected.height);
            if (!display || expected.width <= 0 || expected.height <= 0 ||
                !CGRectEqualToRect(CGDisplayBounds(display), r)) return NULL;
            CVPanelDisplay *source = [[CVPanelDisplay alloc] initWithDisplay:display bounds:r];
            [source start];
            return (void *)CFBridgingRetain(source);
        }
        return NULL;
    }
}

int64_t cv_stream_revision(void *token) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) return [(__bridge CVPanelDisplay *)token revision];
        return -1;
    }
}
int64_t cv_stream_copy(void *token, unsigned char *rgba, size_t length, int stride) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            return [(__bridge CVPanelDisplay *)token copyPixels:rgba length:length stride:stride region:NULL];
        }
        return -1;
    }
}
int64_t cv_stream_crop(void *token, cv_capture_rect region, unsigned char *rgba, size_t length, int stride) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            return [(__bridge CVPanelDisplay *)token copyPixels:rgba length:length stride:stride region:&region];
        }
        return -1;
    }
}
void cv_stream_close(void *token) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            CVPanelDisplay *source = CFBridgingRelease(token);
            [source close];
        }
    }
}
