//go:build darwin && cgo

#import <Vision/Vision.h>
#import <CoreGraphics/CoreGraphics.h>
#include "bridge.h"

// Vision coordinates start in the lower left. Keep all recognized strings
// inside this autorelease pool. A failed or ambiguous search returns no box.
static int findMatchingBox(CGImageRef image, NSString *label, BOOL fast, CGSize original, cv_capture_rect *out) API_AVAILABLE(macos(10.15));
static int findMatchingBox(CGImageRef image, NSString *label, BOOL fast, CGSize original, cv_capture_rect *out) {
    VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
    request.recognitionLevel = fast ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
    // Code editors use small labels relative to the height of the window.
    request.minimumTextHeight = 0.004f;
    request.usesLanguageCorrection = NO;
    NSError *error = nil;
    if (!fast && [label rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0x0400, 0x0100)]].location != NSNotFound) {
        if (@available(macOS 12.0, *)) {
            NSArray *languages = [request supportedRecognitionLanguagesAndReturnError:&error];
            if (![languages containsObject:@"ru-RU"]) return -1;
            request.recognitionLanguages = @[@"ru-RU", @"en-US"];
        } else {
            return -1;
        }
    } else {
        request.recognitionLanguages = @[@"en-US"];
    }
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    if (![handler performRequests:@[request] error:&error]) return -1;
    NSCharacterSet *word = NSCharacterSet.alphanumericCharacterSet;
    VNRecognizedText *best = nil;
    NSRange bestRange = NSMakeRange(0, 0);
    BOOL exact = NO, ambiguous = NO;
    for (VNRecognizedTextObservation *observation in request.results) {
        VNRecognizedText *candidate = [observation topCandidates:1].firstObject;
        NSString *line = candidate.string;
        if (!line.length || candidate.confidence < 0.30) continue;
        NSUInteger cursor = 0;
        while (cursor < line.length) {
            NSRange range = [line rangeOfString:label options:NSCaseInsensitiveSearch
                                          range:NSMakeRange(cursor, line.length - cursor)];
            if (range.location == NSNotFound || !range.length) break;
            cursor = NSMaxRange(range);
            if ((range.location && [word characterIsMember:[line characterAtIndex:range.location - 1]]) ||
                (cursor < line.length && [word characterIsMember:[line characterAtIndex:cursor]])) continue;
            // A standalone label in a tree outranks a mention in prose.
            // Equal matches are ambiguous, regardless of recognition order.
            BOOL whole = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                          caseInsensitiveCompare:label] == NSOrderedSame;
            if (best && exact == whole) {
                if (whole) return -1;
                ambiguous = YES;
                continue;
            }
            if (exact) continue;
            best = candidate;
            bestRange = range;
            exact = whole;
            ambiguous = NO;
        }
    }
    if (!best) return 0;
    if (ambiguous) return -1;
    VNRectangleObservation *position = [best boundingBoxForRange:bestRange error:&error];
    if (!position || error) return -1;
    CGRect box = position.boundingBox;
    CGFloat width = original.width, height = original.height;
    CGRect pixels = CGRectIntegral(CGRectMake(box.origin.x * width, (1 - CGRectGetMaxY(box)) * height,
                                              box.size.width * width, box.size.height * height));
    pixels = CGRectIntersection(pixels, CGRectMake(0, 0, width, height));
    if (CGRectIsEmpty(pixels)) return -1;
    *out = (cv_capture_rect){(int)pixels.origin.x, (int)pixels.origin.y, (int)pixels.size.width, (int)pixels.size.height};
    return 1;
}

// Retry a miss on the same pixels. Keep the entire window so that a second
// matching label elsewhere remains ambiguous. Never retry a known ambiguity.
static CGImageRef copyEnlargedLabelImage(CGImageRef source) {
    size_t width = CGImageGetWidth(source), height = CGImageGetHeight(source);
    size_t scale = width * height <= 12000000 / 9 ? 3 : 2;
    if (width * height > 12000000 / (scale * scale)) return NULL;
    width *= scale;
    height *= scale;
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0,
        CGImageGetColorSpace(source), kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
    if (!ctx) return NULL;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), source);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static CGImageRef copyTextImage(const unsigned char *pixels, int width, int height, int stride) {
    if (!pixels || width < 1 || height < 1 || stride < width * 4) return NULL;
    // Own the data for the lifetime of the Vision request.
    CFDataRef data = CFDataCreate(NULL, pixels, ((CFIndex)height - 1) * stride + width * 4);
    if (!data) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CFRelease(data);
    if (!provider) return NULL;
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(width, height, 8, 32, stride, rgb,
        kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast, provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(rgb);
    CGDataProviderRelease(provider);
    return image;
}

int cv_video_text(const unsigned char *pixels, int width, int height, int stride, cv_video_line *lines, int capacity) {
    @autoreleasepool {
        if (@available(macOS 10.15, *)) {
            CGImageRef image = copyTextImage(pixels, width, height, stride);
            if (!image) return -1;
            VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
            request.recognitionLevel = VNRequestTextRecognitionLevelFast;
            request.minimumTextHeight = 0.014f;
            request.recognitionLanguages = @[@"en-US"];
            request.usesLanguageCorrection = NO;
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
            CGImageRelease(image);
            if (![handler performRequests:@[request] error:nil]) return -1;
            int n = 0;
            for (VNRecognizedTextObservation *observation in request.results) {
                if (n >= capacity) break;
                VNRecognizedText *candidate = [observation topCandidates:1].firstObject;
                NSString *text = candidate.string;
                if (candidate.confidence < 0.45 || text.length < 2 ||
                    ![text getCString:lines[n].text maxLength:sizeof(lines[n].text) encoding:NSUTF8StringEncoding]) continue;
                CGRect box = observation.boundingBox;
                CGRect rect = CGRectIntegral(CGRectMake(box.origin.x * width, (1 - CGRectGetMaxY(box)) * height,
                                                        box.size.width * width, box.size.height * height));
                rect = CGRectIntersection(rect, CGRectMake(0, 0, width, height));
                if (CGRectIsEmpty(rect)) continue;
                lines[n++].bounds = (cv_capture_rect){(int)rect.origin.x, (int)rect.origin.y,
                                                       (int)rect.size.width, (int)rect.size.height};
            }
            return n;
        }
    }
    return -1;
}

int cv_find_text(const unsigned char *pixels, int width, int height, int stride, const char *label, cv_capture_rect *out) {
    @autoreleasepool {
        if (@available(macOS 10.15, *)) {
            NSString *phrase = [NSString stringWithUTF8String:label];
            if (!phrase.length) return -1;
            CGImageRef image = copyTextImage(pixels, width, height, stride);
            if (!image) return -1;
            CGSize original = CGSizeMake(width, height);
            int result = 0;
            if ([phrase canBeConvertedToEncoding:NSASCIIStringEncoding]) result = findMatchingBox(image, phrase, YES, original, out);
            if (result == 0) result = findMatchingBox(image, phrase, NO, original, out);
            if (result == 0) {
                CGImageRef enlarged = copyEnlargedLabelImage(image);
                if (enlarged) {
                    result = findMatchingBox(enlarged, phrase, NO, original, out);
                    CGImageRelease(enlarged);
                }
            }
            CGImageRelease(image);
            return result;
        }
    }
    return -1;
}
